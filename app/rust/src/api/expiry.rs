//! Reminders and the widget for documents that expire: only what the user
//! chose. `Expiry.kt` does the rest.

use vault_core::store;

/// What the vault's documents may show outside the vault, while it is locked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExpirySettings {
    /// Whether to remind the user.
    pub remind: bool,
    /// How many days before a document expires, latest first. 0 is the day
    /// itself.
    pub days_before: Vec<u16>,
    /// What the widget on the home screen shows.
    pub widget: ExpiryWidget,
}

/// What the widget on the home screen shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExpiryWidget {
    /// Nothing about the vault.
    Off,
    /// How many documents expire soon.
    Count,
    /// Their names too.
    Names,
}

impl From<store::ExpirySettings> for ExpirySettings {
    fn from(s: store::ExpirySettings) -> Self {
        Self {
            remind: s.remind,
            days_before: s.days_before,
            widget: match s.widget {
                store::ExpiryWidget::Off => ExpiryWidget::Off,
                store::ExpiryWidget::Count => ExpiryWidget::Count,
                store::ExpiryWidget::Names => ExpiryWidget::Names,
            },
        }
    }
}

impl From<ExpirySettings> for store::ExpirySettings {
    fn from(s: ExpirySettings) -> Self {
        Self {
            remind: s.remind,
            days_before: s.days_before,
            widget: match s.widget {
                ExpiryWidget::Off => store::ExpiryWidget::Off,
                ExpiryWidget::Count => store::ExpiryWidget::Count,
                ExpiryWidget::Names => store::ExpiryWidget::Names,
            },
        }
    }
}
