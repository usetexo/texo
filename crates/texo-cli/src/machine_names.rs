//! Human-facing machine identity for the selected broker. Addressing always uses the stable name.
use texo_proto::remote::{RemoteLabels, machine_caption};

pub(crate) struct MachineName {
    pub machine: String,
    pub display_name: String,
}

impl MachineName {
    pub fn selected(at: Option<&str>) -> Self {
        Self::with_labels(at, &RemoteLabels::load())
    }

    pub fn with_labels(at: Option<&str>, labels: &RemoteLabels) -> Self {
        let machine = at.map(str::to_owned).unwrap_or_else(|| {
            crate::relay::load()
                .map(|config| config.name)
                .unwrap_or_else(|_| texo_proto::paths::layout_machine_in(&texo_proto::paths::root()))
        });
        let display_name = labels.label(&machine).to_owned();
        Self {
            machine,
            display_name,
        }
    }

    pub fn caption(&self) -> String {
        machine_caption(&self.machine, &self.display_name)
    }
}
