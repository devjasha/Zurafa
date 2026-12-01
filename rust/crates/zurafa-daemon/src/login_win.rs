//! The login server needs Linux accounts; on Windows nothing ever makes its `Config`.
use serde_json::Value;
use std::{io, sync::Arc};
use tokio::io::BufReader;

pub enum Config {}

pub async fn handle<S>(_stream: BufReader<S>, config: Arc<Config>, _principal: Value, _headers: Vec<(String, String)>) {
    match *config {}
}

pub async fn run() -> io::Result<()> {
    Err(io::Error::other("the login server needs a Linux host"))
}
