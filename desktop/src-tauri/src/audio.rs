//! Spectrum of whatever the computer is playing, for the full-screen visualizer.
//!
//! - Windows: WASAPI loopback of the default output device (no permission needed)
//! - Linux: the PulseAudio/PipeWire monitor of the default output, via ALSA
//!
//! Capture runs on its own thread only while full screen is open with the
//! visualizer on, and sends `BANDS` levels (0–255) about 60 times a second.

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use realfft::RealFftPlanner;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter, Manager};

pub const BANDS: usize = 48;
const FFT_SIZE: usize = 4096;
const LOW_HZ: f32 = 40.0;
const HIGH_HZ: f32 = 16_000.0;
/// Levels below this are silence; this much above it is full height.
const FLOOR_DB: f32 = -72.0;
const RANGE_DB: f32 = 58.0;

/// A running capture. Dropping it stops the thread and releases the device.
pub struct Visualizer {
    running: Arc<AtomicBool>,
}

impl Drop for Visualizer {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Relaxed);
    }
}

/// Starts capturing and emitting `spectrum` events to `window`.
pub fn start(app: AppHandle, window: &'static str) -> Visualizer {
    let running = Arc::new(AtomicBool::new(true));
    let flag = running.clone();
    std::thread::spawn(move || {
        if let Err(message) = run(&app, window, &flag) {
            let _ = app.emit_to(window, "spectrum-unavailable", &message);
            if let Some(stream) = app.try_state::<crate::stream::Stream>() {
                stream.publish(&app, "spectrum-unavailable", &message);
            }
        }
    });
    Visualizer { running }
}

struct Capture {
    /// The most recent mono samples, oldest first.
    samples: Vec<f32>,
    last_data: Instant,
}

fn run(app: &AppHandle, window: &'static str, running: &AtomicBool) -> Result<(), String> {
    let (device, config) = capture_device()?;
    let channels = config.channels() as usize;
    let sample_rate = config.sample_rate().0 as f32;
    let capture = Arc::new(Mutex::new(Capture { samples: vec![0.0; FFT_SIZE], last_data: Instant::now() }));

    let stream_config: cpal::StreamConfig = config.clone().into();
    let error = |_: cpal::StreamError| {};
    macro_rules! build {
        ($t:ty) => {{
            let capture = capture.clone();
            device.build_input_stream::<$t, _, _>(
                &stream_config,
                move |data: &[$t], _| {
                    let mut capture = capture.lock().unwrap();
                    let frames = data.len() / channels.max(1);
                    let keep = FFT_SIZE.saturating_sub(frames);
                    let drop = capture.samples.len() - keep;
                    capture.samples.drain(..drop);
                    for frame in data.chunks(channels.max(1)).skip(frames.saturating_sub(FFT_SIZE)) {
                        let sum: f32 = frame.iter().map(|&s| cpal::Sample::to_sample::<f32>(s)).sum();
                        capture.samples.push(sum / frame.len() as f32);
                    }
                    capture.last_data = Instant::now();
                },
                error,
                None,
            )
        }};
    }
    let stream = match config.sample_format() {
        cpal::SampleFormat::F32 => build!(f32),
        cpal::SampleFormat::I16 => build!(i16),
        cpal::SampleFormat::I32 => build!(i32),
        cpal::SampleFormat::U16 => build!(u16),
        other => return Err(format!("Unsupported audio format {other}")),
    }
    .map_err(|e| e.to_string())?;
    stream.play().map_err(|e| e.to_string())?;

    let fft = RealFftPlanner::<f32>::new().plan_fft_forward(FFT_SIZE);
    let window_fn: Vec<f32> = (0..FFT_SIZE)
        .map(|i| 0.5 - 0.5 * (2.0 * std::f32::consts::PI * i as f32 / (FFT_SIZE - 1) as f32).cos())
        .collect();
    let edges = band_edges(sample_rate);
    let mut input = fft.make_input_vec();
    let mut output = fft.make_output_vec();
    let mut silent_frames = 0;

    while running.load(Ordering::Relaxed) {
        let frame_start = Instant::now();
        let fresh = {
            let capture = capture.lock().unwrap();
            for (i, sample) in capture.samples.iter().enumerate() {
                input[i] = sample * window_fn[i];
            }
            // WASAPI stops calling back when nothing is playing.
            capture.last_data.elapsed() < Duration::from_millis(150)
        };
        let levels = if fresh {
            silent_frames = 0;
            let _ = fft.process(&mut input, &mut output);
            levels(&output, &edges)
        } else {
            silent_frames += 1;
            vec![0u8; BANDS]
        };
        // Keep sending zeros briefly so the bars settle, then stay quiet.
        if silent_frames < 30 {
            let _ = app.emit_to(window, "spectrum", &levels);
            if let Some(stream) = app.try_state::<crate::stream::Stream>() {
                stream.publish(app, "spectrum", &levels);
            }
        }
        if let Some(rest) = Duration::from_millis(16).checked_sub(frame_start.elapsed()) {
            std::thread::sleep(rest);
        }
    }
    drop(stream);
    Ok(())
}

/// FFT bin ranges for log-spaced bands between `LOW_HZ` and `HIGH_HZ`.
fn band_edges(sample_rate: f32) -> Vec<(usize, usize)> {
    let bin_hz = sample_rate / FFT_SIZE as f32;
    let high = HIGH_HZ.min(sample_rate / 2.0 - bin_hz);
    let ratio = (high / LOW_HZ).powf(1.0 / BANDS as f32);
    (0..BANDS)
        .map(|band| {
            let from = LOW_HZ * ratio.powi(band as i32);
            let to = from * ratio;
            let start = (from / bin_hz).floor() as usize;
            let end = ((to / bin_hz).ceil() as usize).max(start + 1);
            (start.max(1), end.max(start.max(1) + 1))
        })
        .collect()
}

fn levels(spectrum: &[realfft::num_complex::Complex<f32>], edges: &[(usize, usize)]) -> Vec<u8> {
    let norm = 2.0 / FFT_SIZE as f32;
    edges
        .iter()
        .enumerate()
        .map(|(band, &(start, end))| {
            let end = end.min(spectrum.len());
            let peak = spectrum[start.min(end - 1)..end].iter().map(|c| c.norm()).fold(0.0f32, f32::max) * norm;
            // Music has less energy up high; tilt so the treble isn't flat.
            let tilt = 9.0 * band as f32 / BANDS as f32;
            let db = 20.0 * peak.max(1e-9).log10() + tilt;
            let level = ((db - FLOOR_DB) / RANGE_DB).clamp(0.0, 1.0);
            (level * 255.0).round() as u8
        })
        .collect()
}

#[cfg(windows)]
fn capture_device() -> Result<(cpal::Device, cpal::SupportedStreamConfig), String> {
    // An input stream on an output device records what it plays (loopback).
    let device = cpal::default_host().default_output_device().ok_or("No audio output device")?;
    let config = device.default_output_config().map_err(|e| e.to_string())?;
    Ok((device, config))
}

#[cfg(not(windows))]
fn capture_device() -> Result<(cpal::Device, cpal::SupportedStreamConfig), String> {
    // ALSA's PulseAudio/PipeWire plugin records from PULSE_SOURCE; point it at
    // the monitor of the default output so we hear the music, not the mic.
    if std::env::var_os("PULSE_SOURCE").is_none() {
        std::env::set_var("PULSE_SOURCE", "@DEFAULT_MONITOR@");
    }
    let host = cpal::default_host();
    let device = host
        .input_devices()
        .map_err(|e| e.to_string())?
        .find(|d| d.name().is_ok_and(|n| n == "pulse" || n == "pipewire"))
        .ok_or("PulseAudio or PipeWire is needed for the visualizer")?;
    let config = device.default_input_config().map_err(|e| e.to_string())?;
    Ok((device, config))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bands_cover_the_range_in_order() {
        let edges = band_edges(48_000.0);
        assert_eq!(edges.len(), BANDS);
        assert!(edges.windows(2).all(|w| w[0].0 <= w[1].0));
        assert!(edges.iter().all(|&(s, e)| s >= 1 && e > s && e <= FFT_SIZE / 2 + 1));
    }

    #[test]
    fn a_loud_tone_lights_its_band_only() {
        let sample_rate = 48_000.0;
        let fft = RealFftPlanner::<f32>::new().plan_fft_forward(FFT_SIZE);
        let mut input: Vec<f32> = (0..FFT_SIZE)
            .map(|i| {
                let hann = 0.5 - 0.5 * (2.0 * std::f32::consts::PI * i as f32 / (FFT_SIZE - 1) as f32).cos();
                0.5 * (2.0 * std::f32::consts::PI * 1000.0 * i as f32 / sample_rate).sin() * hann
            })
            .collect();
        let mut output = fft.make_output_vec();
        fft.process(&mut input, &mut output).unwrap();
        let levels = levels(&output, &band_edges(sample_rate));
        let loudest = levels.iter().enumerate().max_by_key(|(_, &l)| l).unwrap().0;
        let edges = band_edges(sample_rate);
        let bin = (1000.0 / (sample_rate / FFT_SIZE as f32)).round() as usize;
        assert!(edges[loudest].0 <= bin + 1 && bin <= edges[loudest].1);
        assert!(levels[0] < 40 && levels[BANDS - 1] < 40);
    }
}
