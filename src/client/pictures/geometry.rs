//! Map output centers to source pixel edges in the original padded crop.
use super::*;
use image::Rgb;

type Point = [f64; 2];

pub(super) struct Warp {
    pub width: u32,
    pub height: u32,
    // Project the unit square onto the four input corners.
    matrix: [[f64; 3]; 3],
}

fn delta(a: Point, b: Point) -> Point {
    [a[0] - b[0], a[1] - b[1]]
}
fn cross(a: Point, b: Point) -> f64 {
    a[0] * b[1] - a[1] * b[0]
}
fn length([x, y]: Point) -> f64 {
    x.hypot(y)
}

impl Warp {
    pub fn new(w: u32, h: u32, options: &Value) -> Result<Self> {
        let scale = options["upscale"].as_f64().unwrap_or(1.);
        let (w, h) = (f64::from(w), f64::from(h));
        let angle = options["rotation_degrees"].as_f64().unwrap_or(0.);
        let (width, height, matrix) = if let Some(value) = options.get("perspective") {
            let corners = value.as_array().context("Expected four corners")?;
            ensure!(corners.len() == 4, "Expected four corners");
            let mut points = [[0.; 2]; 4];
            for (p, corner) in points.iter_mut().zip(corners) {
                let x = corner["x"].as_f64().context("Missing corner x")?;
                let y = corner["y"].as_f64().context("Missing corner y")?;
                ensure!(
                    (0.0..=w).contains(&x) && (0.0..=h).contains(&y),
                    "Corner outside {w}x{h} original crop. Use coordinates relative to the padded PNG."
                );
                *p = [x, y];
            }
            let [a, b, c, d] = points;
            let edges = [delta(b, a), delta(c, b), delta(d, c), delta(a, d)];
            for i in 0..4 {
                ensure!(
                    length(edges[i]) >= 1. && cross(edges[i], edges[(i + 1) % 4]) >= 1.,
                    "Use a convex quadrilateral in clockwise order (top left, top right, bottom right, bottom left) with distinct corners"
                );
            }
            let width = length(edges[0]).max(length(edges[2]));
            let height = length(edges[1]).max(length(edges[3]));
            // Expand the foreshortened axis only when the true ratio is known.
            let (width, height) = match options["aspect_ratio"].as_f64() {
                Some(r) => (width.max(height * r), height.max(width / r)),
                None => (width, height),
            };
            // Solve the two denominator coefficients from the fourth corner.
            let u = delta(b, c);
            let v = delta(d, c);
            let t = delta(delta(a, b), delta(d, c));
            let g = cross(t, v) / cross(u, v);
            let k = cross(u, t) / cross(u, v);
            let axis = |i: usize| [b[i] * (1. + g) - a[i], d[i] * (1. + k) - a[i], a[i]];
            (width, height, [axis(0), axis(1), [g, k, 1.]])
        } else {
            // In screen coordinates positive angles turn clockwise.
            let (sin, cos) = angle.to_radians().sin_cos();
            let width = w * cos.abs() + h * sin.abs();
            let height = h * cos.abs() + w * sin.abs();
            let axis = |a: f64, b: f64, center: f64| {
                [
                    a * width,
                    b * height,
                    (center - a * width - b * height) / 2.,
                ]
            };
            (
                width,
                height,
                [axis(cos, sin, w), axis(-sin, cos, h), [0., 0., 1.]],
            )
        };
        // Ignore tiny trigonometric errors at quarter turns.
        let size = |n: f64| ((n * scale - 1e-8).ceil() as u32).max(1);
        Ok(Self {
            width: size(width),
            height: size(height),
            matrix,
        })
    }

    fn source(&self, u: f64, v: f64) -> Point {
        let [x, y, z] = self.matrix.map(|[a, b, c]| a * u + b * v + c);
        [x / z, y / z]
    }

    pub fn render(&self, image: &RgbImage) -> RgbImage {
        let (w, h) = image.dimensions();
        RgbImage::from_fn(self.width, self.height, |i, j| {
            let [x, y] = self.source(
                (i as f64 + 0.5) / self.width as f64,
                (j as f64 + 0.5) / self.height as f64,
            );
            if !(0.0..=w as f64).contains(&x) || !(0.0..=h as f64).contains(&y) {
                return Rgb([0; 3]);
            }
            imageops::interpolate_bilinear(
                image,
                (x - 0.5).clamp(0., (w - 1) as f64) as f32,
                (y - 0.5).clamp(0., (h - 1) as f64) as f32,
            )
            .unwrap_or(Rgb([0; 3]))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn corners(points: [[u32; 2]; 4]) -> Value {
        json!({"perspective":points.map(|[x,y]|json!({"x":x,"y":y}))})
    }
    #[test]
    fn exact_pixel_centers() {
        let src = RgbImage::from_fn(11, 7, |x, y| Rgb([x as u8, y as u8, 255]));
        let identity = Warp::new(11, 7, &corners([[0, 0], [11, 0], [11, 7], [0, 7]])).unwrap();
        assert_eq!(identity.render(&src), src);
        for (angle, expected) in [
            (90, imageops::rotate90(&src)),
            (-90, imageops::rotate270(&src)),
            (180, imageops::rotate180(&src)),
        ] {
            let warp = Warp::new(11, 7, &json!({"rotation_degrees":angle})).unwrap();
            assert_eq!(warp.render(&src), expected);
        }
    }
    #[test]
    fn projects_corners_and_diagonal_intersection() {
        let mut options = corners([[20, 0], [80, 0], [100, 40], [0, 40]]);
        options["aspect_ratio"] = json!(4);
        options["upscale"] = json!(2);
        let warp = Warp::new(100, 40, &options).unwrap();
        assert_eq!((warp.width, warp.height), (358, 90));
        for (u, v, expected) in [
            (0., 0., [20., 0.]),
            (1., 0., [80., 0.]),
            (1., 1., [100., 40.]),
            (0., 1., [0., 40.]),
            (0.5, 0.5, [50., 15.]),
        ] {
            assert!(length(delta(warp.source(u, v), expected)) < 1e-8);
        }
    }
    #[test]
    fn rejects_invalid_corners_and_oversized_canvas() {
        for quad in [
            [[0, 0], [9, 9], [0, 9], [9, 0]],
            [[0, 0], [9, 0], [9, 0], [0, 9]],
            [[0, 0], [11, 0], [9, 9], [0, 9]],
            [[0, 0], [0, 9], [9, 9], [9, 0]],
        ] {
            assert!(Warp::new(10, 10, &corners(quad)).is_err());
        }
        let args =
            json!({"x":0,"y":0,"width":3000,"height":10,"enhancement":{"rotation_degrees":45}});
        assert!(padded(&args, 3000, 10, 1).is_err());
    }
}
