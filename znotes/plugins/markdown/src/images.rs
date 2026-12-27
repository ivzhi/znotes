//! Local images: read in the background and only from ordinary files.

use crate::bytes::Bytes;
use crate::files::{find, Found};
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Sender};
use std::sync::Arc;

/// Larger files are not shown.
pub const LARGEST: u64 = 50 * 1024 * 1024;

/// What the page gets: MIME type and contents.
pub type Image = (&'static str, Bytes);

/// Called on the reading thread; `false`: the plugin is gone.
pub type Sink = Arc<dyn Fn(u64, u64, Option<Image>) -> bool + Send + Sync>;

/// Whose image, its task, its path as in the document and the folder of the document.
type Job = (u64, u64, String, Option<PathBuf>);

/// Reads files one after another. Nobody waits for the thread: a file on a lost network disk could hold it for minutes.
/// It ends when the reader is dropped.
pub struct Reader {
    sink: Sink,
    jobs: Option<Sender<Job>>,
}

impl Reader {
    pub fn new(sink: Sink) -> Reader {
        Reader { sink, jobs: None }
    }

    /// `key` and `task` come back with the image.
    pub fn read(&mut self, key: u64, task: u64, path: String, folder: Option<PathBuf>) {
        let job = (key, task, path, folder);
        let Some(job) = self.jobs.as_ref().map_or(Some(job.clone()), |j| j.send(job).err().map(|e| e.0)) else {
            return;
        };
        let (jobs, inbox) = channel::<Job>();
        let sink = self.sink.clone();
        let thread = std::thread::Builder::new().name("znotes-md-images".into()).spawn(move || {
            while let Ok((key, task, path, folder)) = inbox.recv() {
                let image = match find(&path, folder.as_deref()) {
                    Found::File(path) => load(&path),
                    Found::Missing | Found::NoFolder => None,
                };
                if !sink(key, task, image) {
                    break;
                }
            }
        });
        if thread.is_ok() && jobs.send(job).is_ok() {
            self.jobs = Some(jobs);
        }
    }
}

fn load(path: &Path) -> Option<Image> {
    // Asked before opening: a named pipe would wait for its other end.
    let ordinary = |m: std::fs::Metadata| m.is_file() && m.len() <= LARGEST;
    std::fs::metadata(path).ok().filter(|m| ordinary(m.clone()))?;
    let file = File::open(path).ok()?;
    // The file may be growing.
    let mut data = Bytes::with_room(LARGEST as usize + 1)?;
    data.fill(&mut file.take(LARGEST + 1)).ok()?;
    (data.len() as u64 <= LARGEST).then(|| (mime(path), data.finished()))
}

/// WebKit finds out the format from the contents. Only SVG, which is text, has to be named.
fn mime(path: &Path) -> &'static str {
    let svg = path.extension().is_some_and(|e| e.eq_ignore_ascii_case("svg"));
    if svg {
        "image/svg+xml"
    } else {
        "image/png"
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::tests::Folder;
    use std::sync::Mutex;
    use std::time::Duration;

    /// 35: what is not an ordinary file of a sane size is not read, and does not hold the thread.
    #[test]
    fn only_ordinary_files() {
        let root = Folder::new("images");
        let (png, svg) = (root.file("a.PNG"), root.file("b.SVG"));
        let pipe = root.0.join("pipe.png");
        assert!(std::process::Command::new("mkfifo").arg(&pipe).status().unwrap().success());
        let file = |name: &str, size| {
            let path = root.0.join(name);
            File::create(&path).unwrap().set_len(size).unwrap();
            path
        };
        let (largest, larger) = (file("largest.png", LARGEST), file("larger.png", LARGEST + 1));

        let (tx, rx) = channel();
        let tx = Mutex::new(tx);
        let mut reader = Reader::new(Arc::new(move |key, task, i: Option<Image>| {
            tx.lock().unwrap().send((key, task, i.map(|i| (i.0, i.1.len())))).is_ok()
        }));
        let paths = [png, "/dev/zero".into(), pipe, root.0.clone(), larger, "/no/such".into(), largest, svg];
        for (i, p) in paths.into_iter().enumerate() {
            reader.read(7, i as u64, p.to_str().unwrap().into(), None);
        }
        let got: Vec<_> = (0..8).map(|_| rx.recv_timeout(Duration::from_secs(60)).unwrap()).collect();
        let none = |i| (7, i, None);
        assert_eq!(got[0], (7, 0, Some(("image/png", 1))));
        assert_eq!(got[1..6], [none(1), none(2), none(3), none(4), none(5)]);
        assert_eq!(got[6..], [(7, 6, Some(("image/png", LARGEST as usize))), (7, 7, Some(("image/svg+xml", 1)))]);
    }
}
