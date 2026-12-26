mod account_identity;
mod accounts_cli;
mod args;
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

fn main() {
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

    if args.first().is_some_and(|arg| arg == "deploy") {
        if args.len() == 2 && matches!(args[1].as_str(), "--help" | "-h") {
            println!("{}", deploy::HELP);
            return;
        }
        if let Err(error) = deploy::run(&args[1..]) {
            eprintln!("{error}");
            std::process::exit(1);
        }
        return;
    }

    if args.first().is_some_and(|arg| arg == "harklight-agent") {
        eprintln!("{}", harklight_agent::run(&args[1..]));
        std::process::exit(1);
    }

    if args.first().is_some_and(|arg| arg == "harklight-child") {
        match harklight_child::run(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "decision-relay") {
        match decision_relay::run_relay(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("decision-request relay stopped: {error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "cursor-exec") {
        match cursor_execution_identity::run(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "rail-exec") {
        match contain::rail_exec(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "rail-action") {
        match rail_action::run(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(2);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "rail-scope-check") {
        match session_rail_scope::run(&args[1..]) {
            Ok(true) => std::process::exit(0),
            Ok(false) => std::process::exit(1),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(2);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "sandbox-exec") {
        match sandbox::run(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "harness-exec") {
        match harness_process::session_exec(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args
        .first()
        .is_some_and(|arg| arg == "harness-writer-revoke")
    {
        match harness_process::revoke_writer(&args[1..]) {
            Ok(()) => std::process::exit(0),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "command-exec") {
        match command_execution::run(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "account-promote") {
        if let Err(error) = account_identity::promote(&args[1..]) {
            eprintln!("{error}");
            std::process::exit(1);
        }
        return;
    }

    if args.first().is_some_and(|arg| arg == "account-identity") {
        if let Err(error) = account_identity::inspect(&args[1..]) {
            eprintln!("{error}");
            std::process::exit(1);
        }
        return;
    }

    if args.first().is_some_and(|arg| arg == "catalog-probe") {
        match catalog_probe::probe(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "capacity-probe") {
        match capacity_probe::probe(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args
        .first()
        .is_some_and(|arg| arg == "cursor-rails-publish")
    {
        match cursor_rails::publish(&args[1..]) {
            Ok(()) => std::process::exit(0),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    // The launcher's boot identity, verbatim — the Elixir reconciler compares a
    // recorded launch's boot identity against the CURRENT boot to prove a
    // reboot orphan (a pid cannot survive the kernel), and the only safe source
    // for that comparison is the SAME implementation that recorded it: a
    // reimplementation that drifted by one field would read live processes as
    // orphans and resolve their fences.
    if args.first().is_some_and(|arg| arg == "boot-identity") {
        match harness_process::print_boot_identity() {
            Ok(()) => std::process::exit(0),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "harness-check") {
        match harness_process::check_group(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args.first().is_some_and(|arg| arg == "harness-group") {
        match harness_process::group(&args[1..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    // A permanent, host-agnostic diagnostic: what does THIS kernel let the containment
    // seam do? Prints the OS release and, on linux, the Landlock ABI and a per-right grant
    // trace for a directory and a device node. Exists because three fleet hosts at one
    // kernel version are not the platform gate, and a grant that EINVALs on a runner needs
    // its cause printed, not guessed. Always exits 0 — it reports, it does not enforce.
    if args.first().is_some_and(|arg| arg == "contain-probe") {
        print!("{}", contain::contain_probe());
        std::process::exit(0);
    }

    // Stage an exact profile and report per-root — the diagnostic the mix suite calls when
    // a rail-exec refusal must be reproduced against the very profile string it was handed.
    if args.first().is_some_and(|arg| arg == "contain-stage") {
        match args.get(1) {
            Some(profile) => print!("{}", contain::contain_stage(profile)),
            None => eprintln!("usage: tightbeam contain-stage <profile>"),
        }
        std::process::exit(0);
    }

    // The tightbeam/updates sentinel's program, started by the gateway.
    if args.first().is_some_and(|arg| arg == "watch-updates") {
        match update_watch::run() {
            Ok(()) => std::process::exit(0),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    // The shipped external-agent skills are local files compiled into this binary;
    // listing or installing them never reaches a gateway. `skill --help` falls
    // through to the ordinary per-command help below.
    if args.first().is_some_and(|arg| arg == "skill")
        && !args.iter().any(|arg| arg == "--help" || arg == "-h")
    {
        match skills::run(&args[1..]) {
            Ok(()) => std::process::exit(0),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
    }

    if args
        .first()
        .is_some_and(|arg| arg == "version" || arg == "--version")
    {
        println!("{}", env!("CARGO_PKG_VERSION"));
        std::process::exit(0);
    }

    // Both run the same script, which takes `upgrade` as its first argument.
    if args
        .first()
        .is_some_and(|arg| arg == "setup" || arg == "upgrade")
        && !args.iter().any(|arg| arg == "--help" || arg == "-h")
    {
        let skipped = usize::from(args[0] == "setup");
        match setup::run(&args[skipped..]) {
            Ok(status) => std::process::exit(status),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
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
