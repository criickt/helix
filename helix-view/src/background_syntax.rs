//! Syntax trees of freshly opened documents, built off the main thread.
//!
//! Compiling the tree-sitter queries of a language for the first time can take tens of
//! milliseconds. [`Editor::open`] leaves the syntax tree of a document unset in that case
//! so that its text can be drawn right away. The tree is built here on a blocking thread
//! and handed back through [`Editor::wait_event`]; the document is then drawn again, with
//! highlights.

use std::{panic, sync::Arc};

use helix_core::{
    syntax::{self, HighlighterError},
    Language, Syntax,
};
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver, UnboundedSender};

use crate::{Document, DocumentId, Editor};

/// A syntax tree that finished building.
#[derive(Debug)]
pub struct BuiltSyntax {
    doc: DocumentId,
    /// The version of the document the tree was built from.
    version: i32,
    language: Language,
    /// `None` if the tree could not be built. The reason has been logged.
    syntax: Option<Syntax>,
}

#[derive(Debug)]
pub struct BackgroundSyntax {
    tx: UnboundedSender<BuiltSyntax>,
    rx: UnboundedReceiver<BuiltSyntax>,
    pending: usize,
}

impl Default for BackgroundSyntax {
    fn default() -> Self {
        let (tx, rx) = unbounded_channel();
        Self { tx, rx, pending: 0 }
    }
}

impl BackgroundSyntax {
    /// The number of documents whose syntax tree is still being built.
    pub fn pending(&self) -> usize {
        self.pending
    }

    /// Starts building the syntax tree of `doc` on a blocking thread.
    ///
    /// Returns `false`, having done nothing, if there is no tokio runtime to do that on.
    pub(crate) fn build(&mut self, doc: &Document, loader: Arc<syntax::Loader>) -> bool {
        let Some(language) = doc.language_config().map(|config| config.language()) else {
            return true;
        };
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            return false;
        };

        let doc_id = doc.id();
        let version = doc.version();
        let text = doc.text().clone();
        let name = doc.display_name().into_owned();
        let tx = self.tx.clone();
        self.pending += 1;

        runtime.spawn_blocking(move || {
            // Whatever happens a result is sent, so that `pending` is counted down.
            let syntax = panic::catch_unwind(panic::AssertUnwindSafe(|| {
                build(text.slice(..), language, &loader, &name)
            }))
            .unwrap_or_else(|_| {
                log::error!("Building the syntax of '{name}' panicked");
                None
            });
            let _ = tx.send(BuiltSyntax {
                doc: doc_id,
                version,
                language,
                syntax,
            });
        });
        true
    }

    /// The next syntax tree that finished building. Does not resolve while none is
    /// being built.
    pub async fn next(&mut self) -> BuiltSyntax {
        if self.pending == 0 {
            return std::future::pending().await;
        }
        match self.rx.recv().await {
            Some(built) => {
                self.pending -= 1;
                built
            }
            // `self.tx` keeps the channel open
            None => std::future::pending().await,
        }
    }

    /// A syntax tree that has already finished building, if there is one.
    pub fn try_next(&mut self) -> Option<BuiltSyntax> {
        let built = self.rx.try_recv().ok()?;
        self.pending -= 1;
        Some(built)
    }
}

fn build(
    text: helix_core::RopeSlice,
    language: Language,
    loader: &syntax::Loader,
    name: &str,
) -> Option<Syntax> {
    Syntax::new(text, language, loader)
        .map_err(|err| {
            // `NoRootConfig` means that there was an issue loading the language/syntax
            // config for the root language of the document. An error must have already
            // been logged by `LanguageData::syntax_config`.
            if err != HighlighterError::NoRootConfig {
                log::warn!("Error building syntax for '{name}': {err}");
            }
        })
        .ok()
}

impl Editor {
    /// Gives a document the syntax tree that was built for it in the background.
    pub fn install_syntax(&mut self, built: BuiltSyntax) {
        let loader = self.syn_loader.load();
        let Some(doc) = self.documents.get_mut(&built.doc) else {
            return;
        };
        let same_language = doc
            .language_config()
            .is_some_and(|config| config.language() == built.language);
        if doc.syntax().is_some() || !same_language {
            return;
        }
        doc.syntax = if doc.version() == built.version {
            built.syntax
        } else {
            // The document was edited before the tree arrived. The queries are compiled
            // by now, so building it again is only a parse.
            build(
                doc.text().slice(..),
                built.language,
                &loader,
                &doc.display_name(),
            )
        };
    }
}
