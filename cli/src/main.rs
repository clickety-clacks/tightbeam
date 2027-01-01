mod account_identity;
mod accounts_cli;
mod args;
mod artifact_get_cli;
mod attempt_diagnostic;
mod base_dir;
mod capacity_cli;
mod capacity_probe;
mod catalog_probe;
mod ceremonies;
mod child_process;
// The wire command description. Its tests prove described commands against the
// parser and request builder; production code reads it once commands derive from it.
#[cfg_attr(not(test), allow(dead_code))]
mod command_contract;
mod command_execution;
mod contain;
mod cursor_execution_identity;
mod cursor_rails;
mod decision_relay;
mod deploy;
mod dispatch;
mod first_run;
mod github_auth;
mod harklight_agent;
mod harklight_child;
mod harness_process;
mod harnesses;
mod identity_apply;
mod lease;
mod onboard_emit;
mod preflight;
mod probe;
mod process_tree;
mod provider_endpoints;
mod rail_action;
mod sandbox;
mod session_connect;
mod session_rail_scope;
mod setup;
mod sign_in_terminal;
mod skills;
mod transcript;
mod transport_receipt;
mod update_watch;
mod users;
mod witness;
mod witness_tree;

fn main() {
    // `run --witness` passes its command's arguments through as raw bytes, so
    // it is read before the UTF-8 argument list is built.
    let raw: Vec<std::ffi::OsString> = std::env::args_os().skip(1).collect();
    if !cursor_execution_identity::running_as_launcher()
        && raw.first().is_some_and(|arg| arg == "run")
    {
        exit_with_result(witness::run_command(&raw[1..]));
    }
    let args: Vec<String> = std::env::args().skip(1).collect();

    if cursor_execution_identity::running_as_launcher()
        && !cursor_execution_identity::launcher_command_allowed(&args)
    {
        eprintln!(
            "Cursor execution launcher refused: only cursor-exec is permitted (rail guards only when invoked unprivileged)"
        );
        std::process::exit(1);
    }

    if args == ["onboard", "--first-run", "--check"] {
        std::process::exit(if first_run::pending() { 0 } else { 1 });
    }

    if args == ["onboard", "--first-run"] {
        if let Err(error) = first_run::run() {
            eprintln!("First-run onboarding: {error}");
            std::process::exit(1);
        }
        return;
    }

    if let Some((command, tail)) = args.split_first() {
        match command.as_str() {
            "deploy" => {
                if matches!(tail, [arg] if arg == "--help" || arg == "-h") {
                    println!("{}", deploy::HELP);
                    return;
                }
                if let Err(error) = deploy::run(tail) {
                    eprintln!("{error}");
                    std::process::exit(1);
                }
                return;
            }
            "harklight-agent" => {
                eprintln!("{}", harklight_agent::run(tail));
                std::process::exit(1);
            }
            "harklight-child" => exit_with_result(harklight_child::run(tail)),
            "decision-relay" => exit_with_result(
                decision_relay::run_relay(tail)
                    .map_err(|error| format!("decision-request relay stopped: {error}")),
            ),
            "cursor-exec" => exit_with_result(cursor_execution_identity::run(tail)),
            "rail-exec" => exit_with_result(contain::rail_exec(tail)),
            "rail-action" => match rail_action::run(tail) {
                Ok(status) => std::process::exit(status),
                Err(error) => {
                    eprintln!("{error}");
                    std::process::exit(2);
                }
            },
            "rail-scope-check" => match session_rail_scope::run(tail) {
                Ok(true) => std::process::exit(0),
                Ok(false) => std::process::exit(1),
                Err(error) => {
                    eprintln!("{error}");
                    std::process::exit(2);
                }
            },
            "sandbox-exec" => exit_with_result(sandbox::run(tail)),
            "harness-exec" => exit_with_result(harness_process::session_exec(tail)),
            "harness-writer-revoke" => {
                exit_with_result(harness_process::revoke_writer(tail).map(|()| 0))
            }
            "command-exec" => exit_with_result(command_execution::run(tail)),
            "account-promote" => {
                if let Err(error) = account_identity::promote(tail) {
                    eprintln!("{error}");
                    std::process::exit(1);
                }
                return;
            }
            "account-identity" => {
                if let Err(error) = account_identity::inspect(tail) {
                    eprintln!("{error}");
                    std::process::exit(1);
                }
                return;
            }
            "catalog-probe" => exit_with_result(catalog_probe::probe(tail)),
            "capacity-probe" => exit_with_result(capacity_probe::probe(tail)),
            "cursor-rails-publish" => exit_with_result(cursor_rails::publish(tail).map(|()| 0)),
            // The launcher's boot identity, verbatim — the Elixir reconciler compares a
            // recorded launch's boot identity against the CURRENT boot to prove a
            // reboot orphan (a pid cannot survive the kernel), and the only safe source
            // for that comparison is the SAME implementation that recorded it: a
            // reimplementation that drifted by one field would read live processes as
            // orphans and resolve their fences.
            "boot-identity" => exit_with_result(harness_process::print_boot_identity().map(|()| 0)),
            "harness-check" => exit_with_result(harness_process::check_group(tail)),
            "harness-group" => exit_with_result(harness_process::group(tail)),
            // A permanent, host-agnostic diagnostic: what does THIS kernel let the containment
            // seam do? Prints the OS release and, on linux, the Landlock ABI and a per-right grant
            // trace for a directory and a device node. Exists because three fleet hosts at one
            // kernel version are not the platform gate, and a grant that EINVALs on a runner needs
            // its cause printed, not guessed. Always exits 0 — it reports, it does not enforce.
            "contain-probe" => {
                print!("{}", contain::contain_probe());
                std::process::exit(0);
            }
            // Stage an exact profile and report per-root — the diagnostic the mix suite calls when
            // a rail-exec refusal must be reproduced against the very profile string it was handed.
            "contain-stage" => {
                match tail.first() {
                    Some(profile) => print!("{}", contain::contain_stage(profile)),
                    None => eprintln!("usage: tightbeam contain-stage <profile>"),
                }
                std::process::exit(0);
            }
            // The tightbeam/updates sentinel's program, started by the gateway.
            "watch-updates" => exit_with_result(update_watch::run().map(|()| 0)),
            // The shipped external-agent skills are local files compiled into this binary;
            // listing or installing them never reaches a gateway. `skill --help` falls
            // through to the ordinary per-command help below.
            "skill" if !tail.iter().any(|arg| arg == "--help" || arg == "-h") => {
                exit_with_result(skills::run(tail).map(|()| 0))
            }
            "version" | "--version" => {
                println!("{}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0);
            }
            // Both run the same script, which takes `upgrade` as its first argument.
            "setup" | "upgrade" if !tail.iter().any(|arg| arg == "--help" || arg == "-h") => {
                let script_args = if command == "setup" { tail } else { &args };
                exit_with_result(setup::run(script_args));
            }
            _ => {}
        }
    }

    let (parsed, ignored_flags) = args::parse_with_ignored_flags(args);
    // A flag the command never read changes nothing. Say so on stderr only, so
    // stdout and the exit status stay exactly as they were.
    for flag in ignored_flags {
        eprintln!("tightbeam: warning: --{flag} was ignored; this command does not read it");
    }
    match parsed {
        Ok(args::Command::Help) => {
            println!(
                "{}",
                args::render_help(
                    harnesses::load_optional(Some(
                        attempt_diagnostic::command_context::CommandContext::catalog(
                            attempt_diagnostic::command_context::CatalogOrigin::Help
                        )
                    ))
                    .as_ref()
                )
            )
        }
        Ok(args::Command::CommandHelp(command)) => {
            match args::render_command_help(
                harnesses::load_optional(Some(
                    attempt_diagnostic::command_context::CommandContext::catalog(
                        attempt_diagnostic::command_context::CatalogOrigin::CommandHelp,
                    ),
                ))
                .as_ref(),
                &command,
            ) {
                Some(entry) => println!("{entry}"),
                None => {
                    eprintln!("no such command: {command} — run 'tightbeam help' for usage");
                    std::process::exit(1);
                }
            }
        }
        Ok(command) => {
            if let Err(error) = dispatch::run(command) {
                eprintln!("{error}");
                std::process::exit(session_connect::exit_status(&error).unwrap_or(1));
            }
        }
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(1);
        }
    }
}

fn exit_with_result(result: Result<i32, String>) -> ! {
    match result {
        Ok(status) => std::process::exit(status),
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(1);
        }
    }
}
