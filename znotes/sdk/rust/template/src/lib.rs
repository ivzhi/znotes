//! A znotes plugin. Build: ./build.sh → dist/{{project-name}}/; install: Plugins › Manage Plugins… › Install from Folder…
//! API: docs/plugins/rust-sdk.md in the znotes repository.

use znotes_plugin::*;

struct MyPlugin;

impl Plugin for MyPlugin {
    fn init(host: Host) -> Result<Self> {
        host.register_command(&Command::new("hello", "Привет", "Hello"))?;
        Ok(MyPlugin)
    }

    fn on_command(&mut self, _host: Host, id: &str, doc: Option<Doc>) -> Result<()> {
        let (Some(doc), "hello") = (doc, id) else { return Err(Error::PLUGIN) };
        // Insert a greeting at every caret / replace every selected range, as one Undo step.
        let rev = doc.info()?.rev;
        let edits: Vec<Edit> = doc.selection()?.ranges.into_iter().map(|r| Edit::new(r, "Привет!")).collect();
        doc.apply_edits(rev, &edits, "Привет")
    }
}

znotes_plugin!(MyPlugin);
