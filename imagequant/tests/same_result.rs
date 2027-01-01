//! Ways of being quicker that mustn't change the result

use imagequant::{Attributes, Image, RGBA};

const WIDTH: usize = 400;
const HEIGHT: usize = 420;

/// A smooth gradient on the left, where dithering has the most to do, noise on the right, and
/// some of it translucent
fn picture() -> Vec<RGBA> {
    (0..WIDTH * HEIGHT).map(|i| {
        let (x, y) = (i % WIDTH, i / WIDTH);
        let noise = (i as u32).wrapping_mul(0x9E37_79B9).rotate_left(11).wrapping_mul(0x85EB_CA6B).to_le_bytes();
        let noise = |channel: usize| if x < WIDTH / 2 { 0 } else { noise[channel] / 4 };
        RGBA {
            r: (x / 3) as u8 + noise(0),
            g: (y / 3) as u8 + noise(1),
            b: ((x + y) / 5) as u8 + noise(2),
            a: if y % 100 < 80 { 255 } else { 155 + (y % 100) as u8 },
        }
    }).collect()
}

fn attributes(speed: i32, max_colors: u32) -> Attributes {
    let mut attributes = Attributes::new();
    attributes.set_speed(speed).unwrap();
    attributes.set_max_colors(max_colors).unwrap();
    attributes
}

fn quantize(attributes: &Attributes, image: &mut Image<'_>, dithering: f32) -> (Vec<RGBA>, Vec<u8>) {
    let mut result = attributes.quantize(image).unwrap();
    result.set_dithering_level(dithering).unwrap();
    result.remapped(image).unwrap()
}

#[test]
fn on_any_number_of_cores() {
    let pixels = picture();
    // higher speeds dither in separate parts, one for each core
    for (speed, dithering) in [(1, 1.), (3, 0.), (8, 0.)] {
        let [one, many] = [1, 7].map(|cores| {
            rayon::ThreadPoolBuilder::new().num_threads(cores).build().unwrap().install(|| {
                let attributes = attributes(speed, 256);
                quantize(&attributes, &mut attributes.new_image_borrowed(&pixels, WIDTH, HEIGHT, 0.).unwrap(), dithering)
            })
        });
        assert!(one == many, "speed {speed}, dithering {dithering}");
    }
}

#[test]
fn on_any_number_of_cores_when_palette_entries_are_as_near_as_each_other() {
    let pixels = picture();
    let [one, many] = [1, 7].map(|cores| {
        rayon::ThreadPoolBuilder::new().num_threads(cores).build().unwrap().install(|| {
            let mut attributes = attributes(1, 256);
            // rounds some entries to the same color
            attributes.set_min_posterization(4).unwrap();
            quantize(&attributes, &mut attributes.new_image_borrowed(&pixels, WIDTH, HEIGHT, 0.).unwrap(), 1.)
        })
    });

    assert!(one == many);
}

#[test]
fn from_an_image_that_has_been_used_before() {
    let pixels = picture();
    let new_image = || Attributes::new().new_image_borrowed(&pixels, WIDTH, HEIGHT, 0.).unwrap();
    let mut used = new_image();

    for (speed, max_colors, dithering) in [(3, 256, 1.), (3, 16, 1.), (1, 16, 0.), (1, 100, 1.), (10, 100, 1.), (3, 256, 1.)] {
        let attributes = attributes(speed, max_colors);
        let expected = quantize(&attributes, &mut new_image(), dithering);

        let result = quantize(&attributes, &mut used, dithering);

        assert!(result == expected, "speed {speed}, {max_colors} colors, dithering {dithering}");
    }
}

#[test]
fn from_an_image_with_colors_added_after_it_was_used() {
    let pixels = picture();
    let attributes = attributes(3, 16);
    let new_image = || attributes.new_image_borrowed(&pixels, WIDTH, HEIGHT, 0.).unwrap();
    let color = RGBA { r: 255, g: 0, b: 255, a: 255 };
    let mut fresh = new_image();
    fresh.add_fixed_color(color).unwrap();
    let expected = quantize(&attributes, &mut fresh, 0.);
    let mut used = new_image();
    quantize(&attributes, &mut used, 0.);

    used.add_fixed_color(color).unwrap();
    let result = quantize(&attributes, &mut used, 0.);

    assert!(result.0.contains(&color));
    assert!(result == expected);
}

#[test]
fn from_an_image_with_its_own_importance_map_that_has_been_used_before() {
    let pixels = picture();
    let attributes = attributes(3, 16);
    let importance: Vec<u8> = (0..pixels.len()).map(|i| (i % 251) as u8).collect();
    let new_image = || {
        let mut image = attributes.new_image_borrowed(&pixels, WIDTH, HEIGHT, 0.).unwrap();
        image.set_importance_map(&importance[..]).unwrap();
        image
    };
    let expected = quantize(&attributes, &mut new_image(), 1.);
    let mut used = new_image();
    quantize(&attributes, &mut used, 1.);

    let result = quantize(&attributes, &mut used, 1.);

    assert!(result == expected);
}

#[test]
fn from_images_with_fixed_colors_that_have_been_used_before() {
    // small ones of many sizes, for some to fill the table of counted colors exactly
    for (width, height) in (1..40).flat_map(|width| [(width, 1), (width, 4)]) {
        let pixels = &picture()[WIDTH - 50..][..width * height];
        let attributes = attributes(5, 20);
        let new_image = || {
            let mut image = attributes.new_image_borrowed(pixels, width, height, 0.).unwrap();
            for r in [1, 2] {
                image.add_fixed_color(RGBA { r, g: 200, b: 100, a: 255 }).unwrap();
            }
            image
        };
        let expected = quantize(&attributes, &mut new_image(), 0.);
        let mut used = new_image();
        quantize(&attributes, &mut used, 0.);

        let result = quantize(&attributes, &mut used, 0.);

        assert!(result == expected, "{width} x {height}");
    }
}
