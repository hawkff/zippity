use serde::Serialize;

#[derive(Debug, Serialize)]
pub struct Error {
    pub kind: &'static str,
    pub message: String,
    /// The members 7zz named as compressed in a way it cannot decode.
    #[serde(skip)]
    pub undecodable: Vec<String>,
}

pub type Result<T> = std::result::Result<T, Error>;

impl Error {
    pub fn new(kind: &'static str, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
            undecodable: Vec::new(),
        }
    }
}

/// Some builds leave decoders out, as Homebrew's 7zz does for RAR.
pub fn undecodable(members: Vec<String>) -> Error {
    let message = "This 7zz cannot decode the compression method of some members. Homebrew's build has no RAR decoder; the official 7-Zip build has one";
    Error {
        undecodable: members,
        ..Error::new("damaged", message)
    }
}

impl From<std::io::Error> for Error {
    fn from(error: std::io::Error) -> Self {
        Self::new("io", error.to_string())
    }
}
