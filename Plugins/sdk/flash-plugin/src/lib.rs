//! Self-contained zero-unsafe Rust plugin runtime, Protocol v1 binary wire
//! bindings, proc-macros, host RPC client, and helpers for standalone Flash plugins.
//!
//! Write a standalone plugin binary by implementing [`Plugin`] and annotating a
//! constructor or `Default` struct with `#[flash_plugin::main]` (or calling
//! [`run`]). Zero-Tokio blocking plugins implement [`SyncPlugin`] and use
//! `#[flash_plugin::main(sync)]` (or [`run_sync`]).

#[cfg(test)]
extern crate self as flash_plugin;

pub mod clock;
#[cfg(test)]
mod conformance;
pub mod context;
pub mod events;
#[allow(clippy::all)]
pub mod generated;
pub mod helpers;
pub mod host;
pub mod process;
pub mod runtime;
pub mod state;
pub mod status;
pub mod testing;
pub mod transport;
pub mod which;

pub use clock::{Deadline, ObservedCadences, RefreshGate, Settle, SingleFlight, TimerHandle};
pub use context::{CallCtx, Context};
pub use events::{AppWatch, Event, EventFilter, RunningApplication, ax_notifications, host_events};
pub use flash_plugin_macros::{FlashSettings, commands, main, metadata};
pub use generated::{
    Alert, AxColumnarSnapshot, AxSnapshotRoot, BinaryDecode, BinaryEncode, BinaryError,
    BinaryReader, BinaryValue, BinaryWriter, CallPayload, CarouselValue, DoctorCheckEntry,
    DoctorCheckParams, DoctorCheckReply, DoctorStatus, Effect, EventPayload, EventRule, Frame,
    FrameHeader, FrameKind, HardwareBlockStorage, HardwareDefaultRoute, HardwareGpu,
    HardwareInterfaceCounters, HardwareLocalVolume, HardwarePowerSource, HardwarePowerSources,
    HardwareRouteFamily, HardwareSmartBattery, HintTarget, HintsCollectParams, HintsCollectReply,
    HintsTextGridParams, HintsTextGridReply, HintsValidateParams, HintsValidateReply, HostAeParams,
    HostAeReply, HostAlertParams, HostAppFocusedReply, HostAppInstalledReply, HostAppItemRow,
    HostAppItemsAccessReply, HostAppItemsListReply, HostAppItemsParams, HostAppLookupReply,
    HostAppParams, HostAppRunningAllReply, HostAudioDevice, HostAudioDevicesReply, HostAudioParams,
    HostAudioVolumeReply, HostAxParams, HostCalendarAccessReply, HostCalendarEventRow,
    HostCalendarListReply, HostCalendarParams, HostClipboardParams, HostCommandParams,
    HostCommandReply, HostEmitParams, HostFetchParams, HostFetchReply, HostHardwareCpuReply,
    HostHardwareGpuReply, HostHardwareInterfacesReply, HostHardwareMemoryReply, HostHardwareParams,
    HostHardwarePowerReply, HostHardwareRoutesReply, HostHardwareStorageReply, HostInputParams,
    HostNavigateParams, HostNavigateReply, HostNotifyParams, HostOpenParams, HostOpenReply,
    HostPowerAcquireReply, HostPowerParams, HostProcessEntry, HostProcessParentsReply,
    HostProcessSignalParams, HostProcessSignalReply, HostProcessSignalResult,
    HostProcessSignalTarget, HostProcessSnapshotReply, HostProcessTableParams, HostRunningAppEntry,
    HostServiceCallParams, HostStatusEvalParams, HostStatusEvalReply, HostStatusReadParams,
    HostStatusReadReply, HostSystemParams, HostWifiParams, HostWifiReply, HostWindowBatchOp,
    HostWindowEntry, HostWindowRule, HostWindowScreen, HostWindowsFocusedReply,
    HostWindowsListReply, HostWindowsParams, HostWindowsPlaceReply, HostWindowsRulesReply,
    HostWindowsScreensReply, Item, ItemIcon, ItemPriority, ItemVariant, ItemsQueryParams,
    ItemsQueryReply, KeyChord, KeyModifier, LogLevel, LogLevelChangedPayload, LogPayload,
    MethodTag, OkReply, PerformContext, PerformParams, PerformReply, PingParams, PingReply,
    PluginMountParams, PluginMountReply, PluginSnapshotParams, PluginSnapshotReply, Rect,
    ReplyErrorPayload, ReplyOutcome, ServiceCallContext, ServiceCallParams, ServiceCallReply,
    StatePatchPayload, StateSetPayload, StatusObservedPayload, StatusValue, SubPayload,
    SubmitVariant, TextGridCell, TextGridLine, TimerPriority, TimerSpec, constants,
};
pub use helpers::{
    CommandOutput, CommandView, ItemBuilder, ItemExt, PerformOutcome, TERMINAL_LINK_ROLE,
    item_metadata, run_command, run_command_with_slow_threshold, shorten,
};
pub use host::{AxSnapshotRequest, HostClient, HostError, validate_ax_snapshot};
pub use runtime::{Plugin, SyncPlugin, run, run_sync};
pub use state::{CatalogTable, StatusPublisher};
pub use status::{
    Align, Color, Column, History, MAX_INLINE_PREVIEW_ENCODED_BYTES, Markup, Preview,
    PreviewTooLarge, Published, StatusCarousel, StatusSegment, Style, Table,
};
pub use transport::TransportError;
