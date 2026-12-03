//! `zurafa` without a console window, for agent hooks on Windows. Agents start their hooks without
//! a console, so Windows gives a console program a window of its own: a flash on every tool call.
#![windows_subsystem = "windows"]
include!("main.rs");
