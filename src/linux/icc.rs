//! Writes the small ICC display profile that carries Display colour to KDE.
//! It describes an sRGB monitor, with two changes: the primaries make KWin
//! raise or lower the saturation, and the "vcgt" table holds the curves.
use super::vibrance::matrix;

type Matrix = [[f64; 3]; 3];

/// The white point that all profiles use.
const D50: [f64; 3] = [0.9642, 1., 0.8249];
/// White of an sRGB monitor.
const D65: [f64; 3] = [0.3127 / 0.3290, 1., (1. - 0.3127 - 0.3290) / 0.3290];

fn times(a: &Matrix, b: &Matrix) -> Matrix {
    [0, 1, 2].map(|i| [0, 1, 2].map(|j| (0..3).map(|k| a[i][k] * b[k][j]).sum()))
}
fn apply(m: &Matrix, v: [f64; 3]) -> [f64; 3] {
    m.map(|row| row.iter().zip(v).map(|(a, b)| a * b).sum())
}
fn diagonal(v: [f64; 3]) -> Matrix {
    [[v[0], 0., 0.], [0., v[1], 0.], [0., 0., v[2]]]
}
fn inverse(m: &Matrix) -> Matrix {
    // Cofactors, with the indices going round.
    let c = |i: usize, j: usize| {
        let [a, b] = [(i + 1) % 3, (i + 2) % 3];
        let [d, e] = [(j + 1) % 3, (j + 2) % 3];
        m[a][d] * m[b][e] - m[a][e] * m[b][d]
    };
    let det: f64 = (0..3).map(|j| m[0][j] * c(0, j)).sum();
    [0, 1, 2].map(|i| [0, 1, 2].map(|j| c(j, i) / det))
}
/// Bradford adaptation from the monitor's white to the profile's.
fn adaptation() -> Matrix {
    let cone = [
        [0.8951, 0.2664, -0.1614],
        [-0.7502, 1.7135, 0.0367],
        [0.0389, -0.0685, 1.0296],
    ];
    let (from, to) = (apply(&cone, D65), apply(&cone, D50));
    let scale = diagonal([0, 1, 2].map(|i| to[i] / from[i]));
    times(&inverse(&cone), &times(&scale, &cone))
}
/// XYZ of red, green and blue in the columns.
fn srgb() -> Matrix {
    let xy = [[0.64, 0.33], [0.30, 0.60], [0.15, 0.06]];
    let p = [
        xy.map(|[x, y]| x / y),
        [1.; 3],
        xy.map(|[x, y]| (1. - x - y) / y),
    ];
    times(&p, &diagonal(apply(&inverse(&p), D65)))
}
/// KWin converts colours into the space that the profile claims. A monitor
/// with weaker primaries gets stronger numbers for the same colour, so the
/// claim is the inverse of the wanted matrix.
fn colorants(saturation: f64) -> Matrix {
    // The inverse of a saturation matrix is the one with 1/s. Pure grey has
    // none, so it stops a little earlier.
    let undo = matrix(1. / saturation.max(0.02));
    times(&adaptation(), &times(&srgb(), &undo))
}

fn number(v: f64) -> [u8; 4] {
    ((v * 65536.).round() as i32).to_be_bytes()
}
fn numbers(kind: &[u8; 4], values: impl IntoIterator<Item = f64>) -> Vec<u8> {
    let mut b = [kind.as_slice(), &[0; 4]].concat();
    b.extend(values.into_iter().flat_map(number));
    b
}
fn text(s: &str) -> Vec<u8> {
    let utf: Vec<u8> = s.encode_utf16().flat_map(u16::to_be_bytes).collect();
    let mut b = b"mluc\0\0\0\0\0\0\0\x01\0\0\0\x0cenUS".to_vec();
    b.extend((utf.len() as u32).to_be_bytes());
    b.extend(28u32.to_be_bytes());
    b.extend(utf);
    b
}
fn table(curves: &[Vec<u16>; 3]) -> Vec<u8> {
    let mut b = b"vcgt\0\0\0\0\0\0\0\0\0\x03".to_vec();
    b.extend((curves[0].len() as u16).to_be_bytes());
    b.extend([0, 2]);
    b.extend(curves.iter().flatten().flat_map(|v| v.to_be_bytes()));
    b
}

/// `curves` are red, green and blue of the same length.
pub fn profile(saturation: f64, curves: &[Vec<u16>; 3]) -> Vec<u8> {
    let c = colorants(saturation);
    let column = |i: usize| numbers(b"XYZ ", [c[0][i], c[1][i], c[2][i]]);
    // KWin works with this gamma itself, so it changes nothing.
    let gamma = numbers(b"para", [0., 2.2]);
    let tags: Vec<(&[&[u8; 4]], Vec<u8>)> = vec![
        (&[b"desc"], text("QUANT Display colour")),
        (&[b"cprt"], text("No copyright, use freely")),
        (&[b"wtpt"], numbers(b"XYZ ", D50)),
        (
            &[b"chad"],
            numbers(b"sf32", adaptation().into_iter().flatten()),
        ),
        (&[b"rXYZ"], column(0)),
        (&[b"gXYZ"], column(1)),
        (&[b"bXYZ"], column(2)),
        (&[b"rTRC", b"gTRC", b"bTRC"], gamma),
        (&[b"vcgt"], table(curves)),
    ];
    let count: usize = tags.iter().map(|t| t.0.len()).sum();
    let mut offset = 128 + 4 + 12 * count;
    let (mut index, mut data) = ((count as u32).to_be_bytes().to_vec(), Vec::new());
    for (names, mut body) in tags {
        for name in names {
            index.extend(name.as_slice());
            index.extend((offset as u32).to_be_bytes());
            index.extend((body.len() as u32).to_be_bytes());
        }
        body.resize(body.len().next_multiple_of(4), 0);
        offset += body.len();
        data.extend(body);
    }
    let mut out = (offset as u32).to_be_bytes().to_vec();
    out.extend([0; 4]);
    out.extend(b"\x04\x30\0\0mntrRGB XYZ ");
    // 1 January 2026, as the time means nothing here.
    out.extend(b"\x07\xea\0\x01\0\x01\0\0\0\0\0\0acsp");
    out.resize(68, 0);
    out.extend(D50.into_iter().flat_map(number));
    out.resize(128, 0);
    out.extend(index);
    out.extend(data);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn long(b: &[u8], at: usize) -> usize {
        u32::from_be_bytes(b[at..at + 4].try_into().unwrap()) as usize
    }
    fn tag<'a>(b: &'a [u8], name: &[u8]) -> &'a [u8] {
        let at = (0..long(b, 128))
            .map(|i| 132 + i * 12)
            .find(|at| &b[*at..at + 4] == name)
            .unwrap();
        &b[long(b, at + 4)..][..long(b, at + 8)]
    }
    fn xyz(b: &[u8]) -> [f64; 3] {
        [8, 12, 16].map(|at| long(b, at) as u32 as i32 as f64 / 65536.)
    }

    #[test]
    fn the_profile_has_a_sound_structure() {
        let curve: Vec<u16> = (0..1024).map(|i| (i * 64) as u16).collect();
        let b = profile(1.5, &[curve.clone(), curve.clone(), curve]);
        assert_eq!(long(&b, 0), b.len());
        assert_eq!(&b[12..24], b"mntrRGB XYZ ");
        assert_eq!(&b[36..40], b"acsp");
        for i in 0..long(&b, 128) {
            let (at, size) = (long(&b, 136 + i * 12), long(&b, 140 + i * 12));
            assert!(at % 4 == 0 && at + size <= b.len());
        }
        assert_eq!(tag(&b, b"rTRC"), tag(&b, b"bTRC"));
        let vcgt = tag(&b, b"vcgt");
        assert_eq!(vcgt.len(), 18 + 3 * 1024 * 2);
        assert_eq!(&vcgt[12..18], [0, 3, 4, 0, 0, 2]);
        assert_eq!(&vcgt[20..22], 64u16.to_be_bytes());
        let desc = tag(&b, b"desc");
        assert_eq!(desc.len(), 28 + long(desc, 20));
    }

    #[test]
    fn white_stays_white_at_every_saturation() {
        let flat = [vec![0, 65535], vec![0, 65535], vec![0, 65535]];
        for s in [0., 0.5, 1., 2.] {
            let b = profile(s, &flat);
            let all = [b"rXYZ", b"gXYZ", b"bXYZ"].map(|n| xyz(tag(&b, n)));
            for i in 0..3 {
                let sum: f64 = all.iter().map(|c| c[i]).sum();
                assert!((sum - D50[i]).abs() < 1e-3, "{s} {i} {sum}");
            }
        }
        // The usual numbers of sRGB.
        let red = xyz(tag(&profile(1., &flat), b"rXYZ"));
        for (a, b) in red.into_iter().zip([0.4361, 0.2225, 0.0139]) {
            assert!((a - b).abs() < 1e-3, "{red:?}");
        }
    }

    #[test]
    fn the_claimed_primaries_give_the_wanted_matrix() {
        for s in [0.4, 1., 1.6, 2.] {
            let claim = times(&inverse(&adaptation()), &colorants(s));
            let got = times(&inverse(&claim), &srgb());
            for (a, b) in got.iter().flatten().zip(matrix(s).iter().flatten()) {
                assert!((a - b).abs() < 1e-3, "{s} {got:?}");
            }
        }
    }
}
