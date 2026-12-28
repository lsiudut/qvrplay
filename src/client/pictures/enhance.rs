//! Reproducible inspection aids. Keep the decoded original and frame cache intact.
use super::*;
use image::{GrayImage, Rgb};

fn luma(p: &Rgb<u8>) -> u8 {
    let [r, g, b] = p.0.map(u32::from);
    ((77 * r + 150 * g + 29 * b + 128) >> 8) as u8
}

// Match translations on the requested region only. Limit work for large
// crops and require correlation as well as a small absolute residual.
fn align(a: &GrayImage, b: &GrayImage, [x, y, w, h]: [u32; 4]) -> Option<(i32, i32)> {
    let stride = (((w * h) as f64 / 8192.).sqrt().ceil() as usize).max(1);
    let mut best = None;
    let mut error = f64::INFINITY;
    for dy in -4i32..=4 {
        for dx in -4i32..=4 {
            let (mut n, mut sa, mut sb, mut aa, mut ab, mut bb) = (0., 0., 0., 0., 0., 0.);
            let mut total = 0;
            for j in (y..y + h).step_by(stride) {
                for i in (x..x + w).step_by(stride) {
                    total += 1;
                    if let Some(other) =
                        b.get_pixel_checked(i.wrapping_add_signed(dx), j.wrapping_add_signed(dy))
                    {
                        let p = f64::from(a.get_pixel(i, j)[0]);
                        let q = f64::from(other[0]);
                        n += 1.;
                        sa += p;
                        sb += q;
                        aa += p * p;
                        ab += p * q;
                        bb += q * q;
                    }
                }
            }
            if n < 9. || n < total as f64 * 0.8 {
                continue;
            }
            let mse = (aa + bb - 2. * ab) / n;
            let variance = (aa - sa * sa / n) * (bb - sb * sb / n);
            if mse > 20. * 20. || variance <= 0. || ab - sa * sb / n < 0.9 * variance.sqrt() {
                continue;
            }
            let cost = mse + 0.1 * f64::from(dx * dx + dy * dy);
            if cost < error {
                best = Some((dx, dy));
                error = cost;
            }
        }
    }
    best
}

fn contrast(image: &mut RgbImage) {
    let mut hist = [0u32; 256];
    for p in image.pixels() {
        hist[luma(p) as usize] += 1;
    }
    let cut = image.width() * image.height() / 100;
    let mut left = cut as i64;
    let low = hist
        .iter()
        .position(|&n| {
            left -= i64::from(n);
            left < 0
        })
        .unwrap();
    let mut right = cut as i64;
    let high = hist
        .iter()
        .rposition(|&n| {
            right -= i64::from(n);
            right < 0
        })
        .unwrap();
    if high <= low + 4 {
        return;
    }
    for v in image.as_mut() {
        *v = ((usize::from(*v).clamp(low, high) - low) * 255 / (high - low)) as u8;
    }
}

pub(super) fn apply(
    original: &RgbImage,
    region: [u32; 4],
    stamp: i64,
    extras: &[(i64, RgbImage)],
    options: &Value,
) -> Result<(RgbImage, Value)> {
    let (w, h) = original.dimensions();
    let mut accepted = Vec::new();
    let mut times = vec![stamp];
    if !extras.is_empty() {
        let a = imageops::grayscale(original);
        for (time, other) in extras {
            if let Some((dx, dy)) = align(&a, &imageops::grayscale(other), region) {
                accepted.push((other, dx, dy));
                times.push(*time);
            }
        }
    }
    let gray = options["grayscale"] == true;
    let stretch = options["auto_contrast"] == true;
    let scale = options["upscale"].as_u64().unwrap_or(1) as u32;
    let slope = options["slope"].as_f64().unwrap_or(0.);
    let mut image = original.clone();
    for (x, y, p) in image.enumerate_pixels_mut() {
        let mut sum = p.0.map(u16::from);
        let mut n = 1;
        for &(other, dx, dy) in &accepted {
            if let Some(q) =
                other.get_pixel_checked(x.wrapping_add_signed(dx), y.wrapping_add_signed(dy))
            {
                for (s, v) in sum.iter_mut().zip(q.0) {
                    *s += u16::from(v);
                }
                n += 1;
            }
        }
        *p = Rgb(sum.map(|s| ((s + n / 2) / n) as u8));
        if gray {
            *p = Rgb([luma(p); 3]);
        }
    }
    if stretch {
        contrast(&mut image);
    }
    if options["rotation_degrees"].as_f64().unwrap_or(0.) != 0.
        || options.get("perspective").is_some()
    {
        image = geometry::Warp::new(w, h, options)?.render(&image);
    } else if scale > 1 {
        image = imageops::resize(&image, w * scale, h * scale, imageops::FilterType::Triangle);
    }
    if slope != 0. {
        let (width, height) = image.dimensions();
        let mid = (width - 1) as f64 / 2.;
        image = RgbImage::from_fn(width, height, |x, y| {
            let src = y as f64 + slope * (x as f64 - mid);
            if !(0.0..=(height - 1) as f64).contains(&src) {
                return Rgb([0; 3]);
            }
            let a = image.get_pixel(x, src.floor() as u32);
            let b = image.get_pixel(x, src.ceil() as u32);
            Rgb(std::array::from_fn(|i| {
                (f64::from(a[i]) * (1. - src.fract()) + f64::from(b[i]) * src.fract()).round() as u8
            }))
        });
    }
    let mut details = json!({"image_order":["original","enhanced"],"width":image.width(),"height":image.height(),
        "frames_used":times.len(),"source_times_ms":times,"upscale":scale,"slope":slope,"auto_contrast":stretch,"grayscale":gray});
    for key in ["rotation_degrees", "perspective", "aspect_ratio"] {
        if let Some(value) = options.get(key) {
            details[key] = value.clone();
        }
    }
    Ok((image, details))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn aligns_translations_and_rejects_unrelated_frames() {
        let original = RgbImage::from_fn(60, 40, |x, y| {
            Rgb([((x * 13 + y * y + x * y) % 200) as u8; 3])
        });
        let shifted = RgbImage::from_fn(60, 40, |x, y| {
            let q = original.get_pixel(x.saturating_sub(2), (y + 1).min(39));
            Rgb([q[0] + 4; 3])
        });
        let (result, details) = apply(
            &original,
            [6, 6, 48, 28],
            123,
            &[(125, shifted), (130, RgbImage::new(60, 40))],
            &json!({}),
        )
        .unwrap();
        assert_eq!(details["source_times_ms"], json!([123, 125]));
        assert_eq!(
            result.get_pixel(10, 10)[0],
            original.get_pixel(10, 10)[0] + 2
        );
        assert_eq!(result.get_pixel(59, 0), original.get_pixel(59, 0));
    }
    #[test]
    fn levels_a_slanted_line_and_stretches_grayscale() {
        let source = RgbImage::from_fn(9, 11, |x, y| {
            if y == x + 1 {
                Rgb([200, 150, 90])
            } else {
                Rgb([30, 30, 30])
            }
        });
        let (result, _) = apply(
            &source,
            [0, 0, 9, 11],
            0,
            &[],
            &json!({"slope":1,"grayscale":true,"auto_contrast":true}),
        )
        .unwrap();
        for x in 0..9 {
            assert_eq!(result.get_pixel(x, 5).0, [255; 3]);
            assert_eq!(result.get_pixel(x, 4).0, [0; 3]);
        }
    }
}
