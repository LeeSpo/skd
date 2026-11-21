use std::sync::Mutex;
use tauri::{Emitter, Manager, Url};

#[derive(Default)]
pub(crate) struct OpenFolders(Mutex<Vec<String>>);

impl OpenFolders {
    pub(crate) fn enqueue(&self, urls: Vec<Url>) -> bool {
        let paths: Vec<_> = urls
            .into_iter()
            .filter(|url| url.scheme() == "file")
            .filter_map(|url| url.to_file_path().ok())
            .filter(|path| path.is_dir())
            .filter_map(|path| path.into_os_string().into_string().ok())
            .collect();
        if paths.is_empty() {
            return false;
        }
        self.0.lock().unwrap().extend(paths);
        true
    }

    pub(crate) fn has_pending(&self) -> bool {
        !self.0.lock().unwrap().is_empty()
    }

    pub(crate) fn take_pending(&self) -> Vec<String> {
        std::mem::take(&mut *self.0.lock().unwrap())
    }
}

pub(crate) fn notify_main_window(app: &tauri::AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = app.show();
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
        // This is only a wake-up signal: the queue also covers requests that
        // arrive before the webview has registered its listener.
        let _ = app.emit_to("main", "folders-opened", ());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn queues_directory_urls_in_order_until_the_webview_drains_them() {
        let temp = tempfile::tempdir().unwrap();
        let first = temp.path().join("项目 'one' #100%");
        let second = temp.path().join("two");
        let file = temp.path().join("file.txt");
        std::fs::create_dir(&first).unwrap();
        std::fs::create_dir(&second).unwrap();
        std::fs::write(&file, "").unwrap();
        let queue = OpenFolders::default();

        assert!(!queue.enqueue(vec![
            Url::parse("https://localhost/").unwrap(),
            Url::from_file_path(&file).unwrap(),
            Url::from_file_path(temp.path().join("missing")).unwrap(),
        ]));
        assert!(queue.enqueue(vec![
            Url::from_directory_path(&first).unwrap(),
            Url::from_file_path(&file).unwrap(),
        ]));
        assert!(queue.enqueue(vec![Url::from_file_path(&second).unwrap()]));
        assert!(queue.has_pending());
        let paths = queue.take_pending();
        assert_eq!(paths.len(), 2);
        assert_eq!(std::path::Path::new(&paths[0]), first.as_path());
        assert_eq!(std::path::Path::new(&paths[1]), second.as_path());
        assert!(queue.take_pending().is_empty());
    }
}
