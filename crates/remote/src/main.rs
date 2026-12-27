//! Joins the phone app and `nominal remote serve`: one TCP port for the local network or a VPN. Each connection gets its own
//! `serve`, whose JSON lines are passed on unchanged in both directions. Lines with `"pc":true` are answered here (folders).
//! docs/PHONE.md says which lines there are.

mod config;
mod folders;
mod install;
mod serve;

use config::Config;

const HELP: &str = "\
nominal-remote: the nominals of this computer in the app on your phone

  nominal-remote             run the server in this terminal
  nominal-remote install     start it now and at every login, then show the code to scan
  nominal-remote pair        show the code to scan again
  nominal-remote new-code    make a new code: every phone has to be connected again
  nominal-remote port <n>    use another port
  nominal-remote uninstall   stop it and don't start it any more

Only for the local network or a VPN: the connection is not encrypted.";

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        [] | ["run"] => Config::load().and_then(|c| serve::run(&c)),
        ["install"] => install::install().and_then(|()| pair()),
        ["uninstall"] => install::uninstall(),
        // `nominal install` runs it after an update: only one that is installed starts again
        ["restart"] => {
            install::restart();
            Ok(())
        }
        ["pair"] => pair(),
        ["new-code"] => Config::load().and_then(|mut c| {
            c.code = config::new_code();
            c.save()?;
            install::restart();
            c.show();
            Ok(())
        }),
        ["port", n] => n.parse::<u16>().ok().filter(|p| *p >= 1024).ok_or("a port is a number from 1024 to 65535".into()).and_then(|p| {
            let mut c = Config::load()?;
            c.port = p;
            c.save()?;
            install::restart();
            c.show();
            Ok(())
        }),
        ["--version" | "-V"] => {
            println!("nominal-remote {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        ["help" | "--help" | "-h"] => {
            println!("{HELP}");
            Ok(())
        }
        _ => Err(HELP.to_owned()),
    };
    if let Err(e) = result {
        eprintln!("{e}");
        std::process::exit(1);
    }
}

fn pair() -> Result<(), String> {
    Config::load()?.show();
    Ok(())
}
