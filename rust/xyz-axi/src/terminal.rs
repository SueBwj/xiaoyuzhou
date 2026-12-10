use std::io::{self, IsTerminal, Write};

pub fn private_terminal() -> bool {
    if std::env::var_os("SSH_CONNECTION").is_some() || std::env::var_os("SSH_TTY").is_some() {
        return false;
    }
    if !io::stdin().is_terminal() || !io::stderr().is_terminal() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::mem::MaybeUninit;
        let mut input = MaybeUninit::<libc::stat>::uninit();
        let mut output = MaybeUninit::<libc::stat>::uninit();
        let mut termios = MaybeUninit::<libc::termios>::uninit();
        unsafe {
            if libc::fstat(libc::STDIN_FILENO, input.as_mut_ptr()) != 0
                || libc::fstat(libc::STDERR_FILENO, output.as_mut_ptr()) != 0
                || libc::tcgetattr(libc::STDIN_FILENO, termios.as_mut_ptr()) != 0
            {
                return false;
            }
            let (input, output, termios) = (
                input.assume_init(),
                output.assume_init(),
                termios.assume_init(),
            );
            input.st_rdev == output.st_rdev
                && libc::tcgetpgrp(libc::STDIN_FILENO) == libc::getpgrp()
                && termios.c_lflag & libc::ICANON != 0
        }
    }
    #[cfg(windows)]
    {
        true
    }
}

pub fn render_qr(payload: &str) -> Result<String, &'static str> {
    let code = qrcode::QrCode::with_error_correction_level(payload.as_bytes(), qrcode::EcLevel::M)
        .map_err(|_| "INVALID_TICKET")?;
    let width = code.width();
    if width > 57 {
        return Err("INVALID_TICKET");
    }
    let colors = code.to_colors();
    let pad = 2;
    let size = width + 2 * pad;
    let dark = |r: usize, c: usize| -> bool {
        r >= pad
            && c >= pad
            && r < width + pad
            && c < width + pad
            && colors[(r - pad) * width + (c - pad)] == qrcode::Color::Dark
    };
    let mut text = String::new();
    for r in (0..size).step_by(2) {
        for c in 0..size {
            let top = !dark(r, c);
            let bottom = r + 1 >= size || !dark(r + 1, c);
            text.push(match (top, bottom) {
                (true, true) => '█',
                (true, false) => '▀',
                (false, true) => '▄',
                (false, false) => ' ',
            });
        }
        text.push('\n');
    }
    Ok(text)
}

pub fn show_qr(payload: &str) -> Result<(), &'static str> {
    let image = render_qr(payload)?;
    let mut terminal = io::stderr().lock();
    write!(
        terminal,
        "Scan with the Xiaoyuzhou app and confirm login:\n\n{image}\n"
    )
    .map_err(|_| "TTY_REQUIRED")?;
    terminal.flush().map_err(|_| "TTY_REQUIRED")
}

#[cfg(test)]
mod tests {
    use super::*;

    // The approved CLI contract requires a scannable QR login without using a real account.
    #[test]
    fn terminal_qr_decodes_to_the_original_ticket() {
        let ticket = "https://www.xiaoyuzhoufm.com/login/qr?ticket=offline-example";
        let drawing = render_qr(ticket).unwrap();
        let lines: Vec<Vec<char>> = drawing.lines().map(|s| s.chars().collect()).collect();
        let scale = 4;
        let border = 4;
        let width = (lines[0].len() + border * 2) * scale;
        let height = (lines.len() * 2 + border * 2) * scale;
        let mut pixels = vec![255u8; width * height];
        for (row, line) in lines.iter().enumerate() {
            for (column, ch) in line.iter().enumerate() {
                let (top, bottom) = match ch {
                    '█' => (255, 255),
                    '▀' => (255, 0),
                    '▄' => (0, 255),
                    ' ' => (0, 0),
                    _ => panic!("unexpected QR glyph"),
                };
                for (part, value) in [top, bottom].into_iter().enumerate() {
                    for y in 0..scale {
                        for x in 0..scale {
                            pixels[((border + row * 2 + part) * scale + y) * width
                                + (border + column) * scale
                                + x] = value;
                        }
                    }
                }
            }
        }
        let mut decoder = quircs::Quirc::default();
        let decoded: Vec<_> = decoder
            .identify(width, height, &pixels)
            .map(|code| code.unwrap().decode().unwrap().payload)
            .collect();
        assert_eq!(decoded, vec![ticket.as_bytes().to_vec()]);
    }
}
