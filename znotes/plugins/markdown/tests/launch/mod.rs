//! Starts a program for a test with three open files and no variables, also when the tests themselves were started
//! with more files open, as the runner of GitHub does: the programs of the plugin would refuse to work.
//!
//! `NSTask` does it with `posix_spawn`. `Command` cannot: to close files it needs `pre_exec`, and so `fork`. Now and then
//! macOS kills the child of a process with threads between `fork` and `exec` ("os_once_t is corrupt"), and the test
//! takes that for a program that has failed.

use objc2::rc::Retained;
use objc2_foundation::*;
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::BorrowedFd;
use std::os::unix::process::ExitStatusExt;
use std::process::{ExitStatus, Output};

/// A started program. It is killed with this value if it has not ended by then.
pub struct Launched {
    task: Retained<NSTask>,
    pub stdin: Option<File>,
    pub stdout: File,
}

/// Our end of a pipe. The one of `NSFileHandle` is closed: the end of the input is when the last one is.
fn ours(end: &NSFileHandle) -> File {
    // SAFETY: the file is open, and stays so until it is closed.
    let file = unsafe { BorrowedFd::borrow_raw(end.fileDescriptor()) }.try_clone_to_owned().unwrap();
    end.closeAndReturnError().unwrap();
    file.into()
}

/// What the program says about errors goes to `errors`, or where the errors of the tests go.
fn launch(program: &str, arguments: &[&str], errors: Option<&NSPipe>) -> Launched {
    let task = NSTask::new();
    let (input, output) = (NSPipe::pipe(), NSPipe::pipe());
    let arguments: Vec<_> = arguments.iter().map(|a| NSString::from_str(a)).collect();
    task.setExecutableURL(Some(&NSURL::fileURLWithPath(&NSString::from_str(program))));
    task.setArguments(Some(&NSArray::from_retained_slice(&arguments)));
    task.setEnvironment(Some(&NSDictionary::new()));
    // SAFETY: pipes are what these take.
    unsafe {
        task.setStandardInput(Some(&input));
        task.setStandardOutput(Some(&output));
        if let Some(errors) = errors {
            task.setStandardError(Some(errors));
        }
    }
    task.launchAndReturnError().unwrap();
    let stdin = Some(ours(&input.fileHandleForWriting()));
    Launched { task, stdin, stdout: ours(&output.fileHandleForReading()) }
}

#[allow(dead_code)] // each file of tests uses its part
impl Launched {
    pub fn start(program: &str, arguments: &[&str]) -> Launched {
        launch(program, arguments, None)
    }

    /// How it has ended. `None`: it has not.
    pub fn ended(&self) -> Option<ExitStatus> {
        (!self.task.isRunning()).then(|| {
            let status = self.task.terminationStatus();
            let exited = self.task.terminationReason() == NSTaskTerminationReason::Exit;
            // As `wait` of the system says it: the code of an exit in the second byte, a signal in the first.
            ExitStatus::from_raw(if exited { status << 8 } else { status })
        })
    }
}

impl Drop for Launched {
    fn drop(&mut self) {
        if self.task.isRunning() {
            self.task.terminate();
            self.task.waitUntilExit();
        }
    }
}

/// Runs the program to its end with `input` as its input.
#[allow(dead_code)]
pub fn output(program: &str, arguments: &[&str], input: &[u8]) -> Output {
    let errors = NSPipe::pipe();
    let mut child = launch(program, arguments, Some(&errors));
    let mut errors = ours(&errors.fileHandleForReading());
    let (mut to, input) = (child.stdin.take().unwrap(), input.to_vec());
    let write = std::thread::spawn(move || to.write_all(&input));
    let read = std::thread::spawn(move || {
        let mut all = Vec::new();
        errors.read_to_end(&mut all).map(|_| all)
    });
    let mut stdout = Vec::new();
    child.stdout.read_to_end(&mut stdout).unwrap();
    let stderr = read.join().unwrap().unwrap();
    let _ = write.join().unwrap(); // it may have ended without reading all
    child.task.waitUntilExit();
    Output { status: child.ended().unwrap(), stdout, stderr }
}
