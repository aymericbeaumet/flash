//! Typed Plugin -> Host RPC client over Protocol v1 direct zero-AST binary frames.

use std::fmt;
use std::time::Duration;

use crate::context::Context;
use crate::generated::{
    AxColumnarSnapshot, AxSnapshotRoot, BinaryValue, HardwareRouteFamily, HostAeParams,
    HostAeReply, HostAlertParams, HostAppFocusedReply, HostAppInstalledReply,
    HostAppItemsAccessReply, HostAppItemsListReply, HostAppItemsParams, HostAppLookupReply,
    HostAppParams, HostAppRunningAllReply, HostAudioDevice, HostAudioDevicesReply, HostAudioParams,
    HostAudioVolumeReply, HostAxParams, HostCalendarAccessReply, HostCalendarListReply,
    HostCalendarParams, HostClipboardParams, HostCommandParams, HostCommandReply, HostEmitParams,
    HostFetchParams, HostFetchReply, HostHardwareCpuReply, HostHardwareGpuReply,
    HostHardwareInterfacesReply, HostHardwareMemoryReply, HostHardwareParams,
    HostHardwarePowerReply, HostHardwareRoutesReply, HostHardwareStorageReply, HostInputParams,
    HostNavigateParams, HostNavigateReply, HostNotifyParams, HostOpenParams, HostOpenReply,
    HostPowerAcquireReply, HostPowerParams, HostProcessParentsReply, HostProcessSignalParams,
    HostProcessSignalReply, HostProcessSignalTarget, HostProcessSnapshotReply,
    HostProcessTableParams, HostServiceCallParams, HostStatusEvalParams, HostStatusEvalReply,
    HostStatusReadParams, HostStatusReadReply, HostSystemParams, HostWifiParams, HostWifiReply,
    HostWindowBatchOp, HostWindowsFocusedReply, HostWindowsListReply, HostWindowsParams,
    HostWindowsPlaceReply, HostWindowsRulesReply, HostWindowsScreensReply, KeyChord, MethodTag,
    OkReply, Rect, ServiceCallReply, StatusValue, constants,
};

/// Error returned by a `ctx.host().*` RPC call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostError(pub String);

impl HostError {
    pub fn message(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for HostError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for HostError {}

/// Validate structural columnar invariants on an [`AxColumnarSnapshot`].
pub fn validate_ax_snapshot(snapshot: &AxColumnarSnapshot) -> Result<(), HostError> {
    let n = snapshot.handles.len();
    if snapshot.roles.len() != n
        || snapshot.titles.len() != n
        || snapshot.frames.len() != n
        || snapshot.parents.len() != n
        || snapshot.enabled.len() != n
    {
        return Err(HostError(
            "ax columnar arrays have mismatched lengths".into(),
        ));
    }
    for &p in &snapshot.parents {
        if p < -1 || (p >= 0 && (p as usize) >= n) {
            return Err(HostError("ax parent index out of bounds".into()));
        }
    }
    if let Some(extra) = &snapshot.extra {
        for col in extra.values() {
            if col.len() != n {
                return Err(HostError("ax extra column has mismatched length".into()));
            }
        }
    }
    Ok(())
}

/// Convenience builder for `host.ax op="snapshot"`.
#[derive(Debug, Clone)]
pub struct AxSnapshotRequest {
    pub root: AxSnapshotRoot,
    pub pid: Option<i32>,
    pub follow: Option<Vec<String>>,
    pub collect: Option<Vec<String>>,
    pub prune_roles: Option<Vec<String>>,
    pub max_nodes: Option<u32>,
}

impl AxSnapshotRequest {
    pub fn windows(pid: i32) -> Self {
        Self {
            root: AxSnapshotRoot::Windows,
            pid: Some(pid),
            follow: None,
            collect: None,
            prune_roles: None,
            max_nodes: None,
        }
    }

    pub fn menu_bar(pid: Option<i32>) -> Self {
        Self {
            root: AxSnapshotRoot::MenuBar,
            pid,
            follow: None,
            collect: None,
            prune_roles: None,
            max_nodes: None,
        }
    }

    pub fn follow(mut self, attrs: &[&str]) -> Self {
        self.follow = Some(attrs.iter().map(|s| (*s).to_owned()).collect());
        self
    }

    pub fn collect(mut self, attrs: &[&str]) -> Self {
        self.collect = Some(attrs.iter().map(|s| (*s).to_owned()).collect());
        self
    }

    pub fn prune_roles(mut self, roles: &[&str]) -> Self {
        self.prune_roles = Some(roles.iter().map(|s| (*s).to_owned()).collect());
        self
    }

    pub fn max_nodes(mut self, max_nodes: u32) -> Self {
        self.max_nodes = Some(max_nodes);
        self
    }

    pub fn into_params(self) -> HostAxParams {
        HostAxParams::Snapshot {
            root: self.root,
            pid: self.pid,
            follow: self.follow,
            collect: self.collect,
            prune_roles: self.prune_roles,
            max_nodes: self.max_nodes,
        }
    }
}

/// Typed handle to all Protocol v1 host RPCs, borrowed from [`Context`].
pub struct HostClient<'a> {
    ctx: &'a Context,
}

impl<'a> HostClient<'a> {
    pub(crate) fn new(ctx: &'a Context) -> Self {
        Self { ctx }
    }

    /// Low-level RPC invocation with raw binary payload bytes and explicit timeout.
    pub async fn call_raw(
        &self,
        method: MethodTag,
        params: Vec<u8>,
        timeout: Duration,
    ) -> Result<Vec<u8>, HostError> {
        self.ctx.call_host_raw(method, params, timeout).await
    }

    // -- host.open ------------------------------------------------------------

    pub async fn open_url(&self, url: &str) -> Result<HostOpenReply, HostError> {
        self.open(HostOpenParams {
            url: Some(url.to_owned()),
            bundle_id: None,
            if_handled: None,
        })
        .await
    }

    pub async fn open_url_if_handled(&self, url: &str) -> Result<HostOpenReply, HostError> {
        self.open(HostOpenParams {
            url: Some(url.to_owned()),
            bundle_id: None,
            if_handled: Some(true),
        })
        .await
    }

    pub async fn open_app(&self, bundle_id: &str) -> Result<HostOpenReply, HostError> {
        self.open(HostOpenParams {
            url: None,
            bundle_id: Some(bundle_id.to_owned()),
            if_handled: None,
        })
        .await
    }

    pub async fn open(&self, params: HostOpenParams) -> Result<HostOpenReply, HostError> {
        self.ctx
            .call_host(MethodTag::HostOpen, &params, Duration::from_secs(10))
            .await
    }

    // -- host.fetch -----------------------------------------------------------

    /// Perform an allowlisted HTTP(S) GET in the host, returning raw bytes in `reply.body`.
    pub async fn fetch(&self, url: &str) -> Result<HostFetchReply, HostError> {
        self.fetch_get(url, None, None).await
    }

    /// Perform an allowlisted HTTP(S) GET in the host with explicit optional limits.
    pub async fn fetch_get(
        &self,
        url: &str,
        timeout_ms: Option<u32>,
        max_bytes: Option<u32>,
    ) -> Result<HostFetchReply, HostError> {
        self.fetch_with(HostFetchParams {
            url: url.to_owned(),
            timeout_ms,
            max_bytes,
            method: None,
            body: None,
            content_type: None,
        })
        .await
    }

    /// Perform an allowlisted HTTP(S) POST in the host with a body and `Content-Type`.
    pub async fn fetch_post(
        &self,
        url: &str,
        body: Vec<u8>,
        content_type: &str,
        timeout_ms: Option<u32>,
        max_bytes: Option<u32>,
    ) -> Result<HostFetchReply, HostError> {
        self.fetch_with(HostFetchParams {
            url: url.to_owned(),
            timeout_ms,
            max_bytes,
            method: Some("POST".to_owned()),
            body: Some(body),
            content_type: Some(content_type.to_owned()),
        })
        .await
    }

    pub async fn fetch_with(&self, params: HostFetchParams) -> Result<HostFetchReply, HostError> {
        let timeout = Duration::from_millis(
            u64::from(
                params
                    .timeout_ms
                    .unwrap_or(constants::quotas::FETCH_TIMEOUT_MS_MAX as u32),
            )
            .saturating_add(5_000),
        );
        self.ctx
            .call_host(MethodTag::HostFetch, &params, timeout)
            .await
    }

    /// Convenience helper matching text endpoints: checks HTTP 2xx and UTF-8.
    pub async fn fetch_text(&self, url: &str) -> Result<String, HostError> {
        let reply = self.fetch(url).await?;
        if !(200..300).contains(&reply.status) {
            return Err(HostError(format!("HTTP {}", reply.status)));
        }
        String::from_utf8(reply.body).map_err(|_| HostError("response is not UTF-8".into()))
    }

    // -- host.app -------------------------------------------------------------

    pub async fn activate(&self, pid: i32) -> Result<(), HostError> {
        self.activate_with_options(pid, None, None).await
    }

    pub async fn activate_with_options(
        &self,
        pid: i32,
        all_windows: Option<bool>,
        restore_minimized: Option<bool>,
    ) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::Activate {
                    pid,
                    all_windows,
                    restore_minimized,
                },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.app activate returned ok=false".into()))
        }
    }

    pub async fn focused(&self) -> Result<HostAppFocusedReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::Focused,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn post_keys(
        &self,
        pid: i32,
        keys: Vec<KeyChord>,
        interval_ms: Option<u32>,
    ) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::PostKeys {
                    pid,
                    keys,
                    interval_ms,
                },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.app post_keys returned ok=false".into()))
        }
    }

    pub async fn app_running(&self, bundle_ids: &[&str]) -> Result<HostAppLookupReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::Running {
                    bundle_ids: bundle_ids.iter().map(|s| (*s).to_owned()).collect(),
                },
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn app_installed(
        &self,
        bundle_ids: &[&str],
    ) -> Result<HostAppInstalledReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::Installed {
                    bundle_ids: bundle_ids.iter().map(|s| (*s).to_owned()).collect(),
                },
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn app_launch(&self, bundle_id: &str) -> Result<HostAppLookupReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::Launch {
                    bundle_id: bundle_id.to_owned(),
                },
                Duration::from_secs(10),
            )
            .await
    }

    pub async fn app_running_all(&self) -> Result<HostAppRunningAllReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::RunningAll,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn app_hide(&self, pid: i32) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::Hide { pid },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.app hide returned ok=false".into()))
        }
    }

    pub async fn app_unhide(&self, pid: i32, all_windows: Option<bool>) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::Unhide { pid, all_windows },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.app unhide returned ok=false".into()))
        }
    }

    pub async fn app_launch_query(&self, query: &str) -> Result<HostAppLookupReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostApp,
                &HostAppParams::LaunchQuery {
                    query: query.to_owned(),
                },
                Duration::from_secs(10),
            )
            .await
    }

    // -- host.input -----------------------------------------------------------

    pub async fn input_borrow_paste_and_submit(
        &self,
        pid: i32,
        bundle_id: &str,
        text: &str,
        new_chat_menu_titles: Option<Vec<String>>,
        submit: bool,
        enter_insert: Option<bool>,
    ) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostInput,
                &HostInputParams::BorrowPasteAndSubmit {
                    pid,
                    bundle_id: bundle_id.to_owned(),
                    text: text.to_owned(),
                    new_chat_menu_titles,
                    submit,
                    enter_insert,
                },
                Duration::from_secs(10),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.input returned ok=false".into()))
        }
    }

    // -- host.ax --------------------------------------------------------------

    pub async fn ax_snapshot(
        &self,
        request: AxSnapshotRequest,
    ) -> Result<AxColumnarSnapshot, HostError> {
        let snapshot: AxColumnarSnapshot = self
            .ctx
            .call_host(
                MethodTag::HostAx,
                &request.into_params(),
                Duration::from_millis(constants::ax_snapshot::TIMEOUT_MS as u64 + 1_000),
            )
            .await?;
        validate_ax_snapshot(&snapshot)?;
        Ok(snapshot)
    }

    pub async fn ax_perform(&self, handle: u64, action: Option<&str>) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostAx,
                &HostAxParams::Perform {
                    handle,
                    action: action.map(ToOwned::to_owned),
                },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.ax perform failed".into()))
        }
    }

    pub async fn ax_set(&self, handle: u64, attribute: &str, value: bool) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostAx,
                &HostAxParams::Set {
                    handle,
                    attribute: attribute.to_owned(),
                    value,
                },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.ax set failed".into()))
        }
    }

    pub async fn ax_select_child(&self, parent: u64, child: u64) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostAx,
                &HostAxParams::SelectChild { parent, child },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.ax select_child failed".into()))
        }
    }

    // -- host.ae --------------------------------------------------------------

    pub async fn ae(&self, params: HostAeParams) -> Result<String, HostError> {
        let timeout_ms = match &params {
            HostAeParams::BrowserTabs { timeout_ms, .. }
            | HostAeParams::BrowserSelect { timeout_ms, .. }
            | HostAeParams::BrowserTabIndex { timeout_ms, .. }
            | HostAeParams::BrowserTabMove { timeout_ms, .. }
            | HostAeParams::ShortcutsList { timeout_ms }
            | HostAeParams::ShortcutRun { timeout_ms, .. }
            | HostAeParams::ChatSubmit { timeout_ms, .. }
            | HostAeParams::MediaNowPlaying { timeout_ms, .. } => timeout_ms
                .unwrap_or(constants::apple_events::DEFAULT_TIMEOUT_MS as u32)
                .clamp(1, constants::apple_events::MAX_TIMEOUT_MS as u32),
        };
        let reply: HostAeReply = self
            .ctx
            .call_host(
                MethodTag::HostAe,
                &params,
                Duration::from_millis(u64::from(timeout_ms).saturating_add(2_000)),
            )
            .await?;
        Ok(reply.result)
    }

    // -- host.wifi ------------------------------------------------------------

    pub async fn wifi(&self, request_authorization: bool) -> Result<HostWifiReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostWifi,
                &HostWifiParams {
                    request_authorization: Some(request_authorization),
                },
                Duration::from_secs(5),
            )
            .await
    }

    // -- host.power -----------------------------------------------------------

    pub async fn power_acquire(&self, seconds: Option<u64>) -> Result<Vec<u32>, HostError> {
        let reply: HostPowerAcquireReply = self
            .ctx
            .call_host(
                MethodTag::HostPower,
                &HostPowerParams::Acquire { seconds },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.ids)
    }

    pub async fn power_release(&self, ids: Vec<u32>) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostPower,
                &HostPowerParams::Release { ids },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.power release returned ok=false".into()))
        }
    }

    // -- host.process_table ---------------------------------------------------

    pub async fn process_parents(&self) -> Result<Vec<(i32, i32)>, HostError> {
        let reply: HostProcessParentsReply = self
            .ctx
            .call_host(
                MethodTag::HostProcessTable,
                &HostProcessTableParams::Parents,
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.pids.into_iter().zip(reply.ppids).collect())
    }

    pub async fn process_list(
        &self,
        pids: Option<Vec<i32>>,
    ) -> Result<HostProcessSnapshotReply, HostError> {
        self.process_list_with_names(pids, false).await
    }

    pub async fn process_list_with_names(
        &self,
        pids: Option<Vec<i32>>,
        include_names: bool,
    ) -> Result<HostProcessSnapshotReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostProcessTable,
                &HostProcessTableParams::List {
                    pids,
                    include_names: include_names.then_some(true),
                },
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn process_tree(&self, root: i32) -> Result<HostProcessSnapshotReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostProcessTable,
                &HostProcessTableParams::Tree { root },
                Duration::from_secs(5),
            )
            .await
    }

    // -- host.hardware --------------------------------------------------------

    pub async fn hardware_cpu(&self) -> Result<HostHardwareCpuReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostHardware,
                &HostHardwareParams::Cpu,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn hardware_gpu(&self) -> Result<HostHardwareGpuReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostHardware,
                &HostHardwareParams::Gpu,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn hardware_memory(&self) -> Result<HostHardwareMemoryReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostHardware,
                &HostHardwareParams::Memory,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn hardware_storage(
        &self,
        include_volumes: bool,
    ) -> Result<HostHardwareStorageReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostHardware,
                &HostHardwareParams::Storage {
                    include_volumes: Some(include_volumes),
                },
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn hardware_interfaces(&self) -> Result<HostHardwareInterfacesReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostHardware,
                &HostHardwareParams::Interfaces,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn hardware_routes(
        &self,
        family: HardwareRouteFamily,
    ) -> Result<HostHardwareRoutesReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostHardware,
                &HostHardwareParams::Routes { family },
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn hardware_power(
        &self,
        include_smart_battery: bool,
    ) -> Result<HostHardwarePowerReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostHardware,
                &HostHardwareParams::Power {
                    include_smart_battery: Some(include_smart_battery),
                },
                Duration::from_secs(5),
            )
            .await
    }

    // -- host.service_call / host.emit / host.status_read ---------------------

    pub async fn service_call(
        &self,
        service: &str,
        method: &str,
        payload: Vec<u8>,
        timeout_ms: Option<u32>,
    ) -> Result<Vec<u8>, HostError> {
        let timeout = Duration::from_millis(
            u64::from(timeout_ms.unwrap_or(constants::deadlines_ms::PERFORM as u32))
                .saturating_add(1_000),
        );
        let reply: ServiceCallReply = self
            .ctx
            .call_host(
                MethodTag::HostServiceCall,
                &HostServiceCallParams {
                    service: service.to_owned(),
                    method: method.to_owned(),
                    payload,
                    timeout_ms,
                },
                timeout,
            )
            .await?;
        Ok(reply.payload)
    }

    pub async fn emit(&self, event: &str, payload: BinaryValue) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostEmit,
                &HostEmitParams {
                    event: event.to_owned(),
                    payload,
                },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.emit returned ok=false".into()))
        }
    }

    pub async fn status_read(&self, key: &str) -> Result<Option<StatusValue>, HostError> {
        let reply: HostStatusReadReply = self
            .ctx
            .call_host(
                MethodTag::HostStatusRead,
                &HostStatusReadParams {
                    key: key.to_owned(),
                },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.value)
    }

    // -- host.system ----------------------------------------------------------

    pub async fn system_action(&self, action: &str) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostSystem,
                &HostSystemParams {
                    action: action.to_owned(),
                },
                Duration::from_secs(15),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.system returned ok=false".into()))
        }
    }

    // -- host.audio -----------------------------------------------------------

    pub async fn audio_step_volume(&self, ticks: i32) -> Result<HostAudioVolumeReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostAudio,
                &HostAudioParams::StepVolume { ticks },
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn audio_toggle_mute(&self) -> Result<HostAudioVolumeReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostAudio,
                &HostAudioParams::ToggleMute,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn audio_output_volume(&self) -> Result<HostAudioVolumeReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostAudio,
                &HostAudioParams::OutputVolume,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn audio_list(&self, direction: &str) -> Result<Vec<HostAudioDevice>, HostError> {
        let reply: HostAudioDevicesReply = self
            .ctx
            .call_host(
                MethodTag::HostAudio,
                &HostAudioParams::List {
                    direction: direction.to_owned(),
                },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.devices)
    }

    pub async fn audio_select(&self, direction: &str, uid: &str) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostAudio,
                &HostAudioParams::Select {
                    direction: direction.to_owned(),
                    uid: uid.to_owned(),
                },
                Duration::from_secs(5),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.audio select returned ok=false".into()))
        }
    }

    // -- host.app_items -------------------------------------------------------

    pub async fn app_items_access(&self, kind: &str) -> Result<HostAppItemsAccessReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostAppItems,
                &HostAppItemsParams::Access {
                    kind: kind.to_owned(),
                },
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn app_items_request_access(
        &self,
        kind: &str,
        timeout: Duration,
    ) -> Result<HostAppItemsAccessReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostAppItems,
                &HostAppItemsParams::RequestAccess {
                    kind: kind.to_owned(),
                },
                timeout,
            )
            .await
    }

    /// Queue `host.app_items request_access` on the FIFO socket before returning
    /// the reply future so a caller can reply immediately while the prompt is
    /// already in flight under the active user call.
    pub async fn start_app_items_request_access(
        &self,
        kind: &str,
        timeout: Duration,
    ) -> Result<
        impl std::future::Future<Output = Result<HostAppItemsAccessReply, HostError>>
        + Send
        + 'static
        + use<>,
        HostError,
    > {
        self.ctx
            .start_host_call(
                MethodTag::HostAppItems,
                &HostAppItemsParams::RequestAccess {
                    kind: kind.to_owned(),
                },
                timeout,
            )
            .await
    }

    pub async fn app_items_list(
        &self,
        kind: &str,
        timeout: Duration,
    ) -> Result<HostAppItemsListReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostAppItems,
                &HostAppItemsParams::List {
                    kind: kind.to_owned(),
                },
                timeout,
            )
            .await
    }

    pub async fn app_items_show(&self, kind: &str, id: &str) -> Result<(), HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostAppItems,
                &HostAppItemsParams::Show {
                    kind: kind.to_owned(),
                    id: id.to_owned(),
                },
                Duration::from_secs(10),
            )
            .await?;
        if reply.ok {
            Ok(())
        } else {
            Err(HostError("host.app_items show returned ok=false".into()))
        }
    }

    // -- host.calendar --------------------------------------------------------

    pub async fn calendar_access(&self) -> Result<HostCalendarAccessReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostCalendar,
                &HostCalendarParams::Access,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn calendar_request_access(
        &self,
        timeout: Duration,
    ) -> Result<HostCalendarAccessReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostCalendar,
                &HostCalendarParams::RequestAccess,
                timeout,
            )
            .await
    }

    pub async fn calendar_list(
        &self,
        from_unix: f64,
        to_unix: f64,
        calendars: Vec<String>,
    ) -> Result<HostCalendarListReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostCalendar,
                &HostCalendarParams::List {
                    from_unix,
                    to_unix,
                    calendars,
                },
                Duration::from_secs(10),
            )
            .await
    }

    // -- host.process_signal --------------------------------------------------

    pub async fn process_signal(
        &self,
        signal: &str,
        targets: Vec<HostProcessSignalTarget>,
    ) -> Result<HostProcessSignalReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostProcessSignal,
                &HostProcessSignalParams {
                    signal: signal.to_owned(),
                    targets,
                },
                Duration::from_secs(5),
            )
            .await
    }

    // -- host.clipboard -------------------------------------------------------

    pub async fn clipboard_write(&self, params: HostClipboardParams) -> Result<bool, HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(MethodTag::HostClipboard, &params, Duration::from_secs(10))
            .await?;
        Ok(reply.ok)
    }

    // -- host.windows ---------------------------------------------------------

    pub async fn windows_screens(&self) -> Result<HostWindowsScreensReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostWindows,
                &HostWindowsParams::Screens,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn windows_list(&self) -> Result<HostWindowsListReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostWindows,
                &HostWindowsParams::List,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn windows_focused(&self) -> Result<HostWindowsFocusedReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostWindows,
                &HostWindowsParams::Focused,
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn windows_apply_batch(
        &self,
        ops: Vec<HostWindowBatchOp>,
    ) -> Result<bool, HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostWindows,
                &HostWindowsParams::ApplyBatch { ops },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.ok)
    }

    pub async fn windows_raise(
        &self,
        window_id: u64,
        switcher: Option<bool>,
    ) -> Result<bool, HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostWindows,
                &HostWindowsParams::Raise {
                    window_id,
                    switcher,
                },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.ok)
    }

    pub async fn windows_place_app_window(
        &self,
        pid: i32,
        frame: Rect,
        screen_identity: &str,
    ) -> Result<HostWindowsPlaceReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostWindows,
                &HostWindowsParams::PlaceAppWindow {
                    pid,
                    frame,
                    screen_identity: screen_identity.to_owned(),
                },
                Duration::from_secs(5),
            )
            .await
    }

    pub async fn windows_set_managed(
        &self,
        active: bool,
        window_ids: Vec<u64>,
    ) -> Result<bool, HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostWindows,
                &HostWindowsParams::SetManaged { active, window_ids },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.ok)
    }

    pub async fn windows_rules(&self) -> Result<HostWindowsRulesReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostWindows,
                &HostWindowsParams::WindowRules,
                Duration::from_secs(5),
            )
            .await
    }

    // -- host.navigate --------------------------------------------------------

    pub async fn navigate(&self, url: &str) -> Result<bool, HostError> {
        let reply: HostNavigateReply = self
            .ctx
            .call_host(
                MethodTag::HostNavigate,
                &HostNavigateParams {
                    url: url.to_owned(),
                },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.handled)
    }

    // -- host.notify ----------------------------------------------------------

    pub async fn notify_send(
        &self,
        title: &str,
        subtitle: Option<&str>,
        body: Option<&str>,
        sound: Option<bool>,
        id: Option<&str>,
    ) -> Result<bool, HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostNotify,
                &HostNotifyParams::Send {
                    title: title.to_owned(),
                    subtitle: subtitle.map(str::to_owned),
                    body: body.map(str::to_owned),
                    sound,
                    id: id.map(str::to_owned),
                },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.ok)
    }

    pub async fn notify_clear(&self, id: Option<&str>) -> Result<bool, HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostNotify,
                &HostNotifyParams::Clear {
                    id: id.map(str::to_owned),
                },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.ok)
    }

    // -- host.alert -----------------------------------------------------------

    pub async fn alert(
        &self,
        title: &str,
        value: Option<&str>,
        style: Option<&str>,
    ) -> Result<bool, HostError> {
        let reply: OkReply = self
            .ctx
            .call_host(
                MethodTag::HostAlert,
                &HostAlertParams {
                    title: title.to_owned(),
                    value: value.map(str::to_owned),
                    style: style.map(str::to_owned),
                },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.ok)
    }

    // -- host.command ---------------------------------------------------------

    pub async fn command(
        &self,
        argv: Vec<String>,
        timeout: Duration,
    ) -> Result<HostCommandReply, HostError> {
        self.ctx
            .call_host(
                MethodTag::HostCommand,
                &HostCommandParams { argv },
                timeout.max(Duration::from_secs(5)),
            )
            .await
    }

    // -- host.status_eval -----------------------------------------------------

    pub async fn status_eval(&self, templates: Vec<String>) -> Result<Vec<String>, HostError> {
        let reply: HostStatusEvalReply = self
            .ctx
            .call_host(
                MethodTag::HostStatusEval,
                &HostStatusEvalParams { templates },
                Duration::from_secs(5),
            )
            .await?;
        Ok(reply.values)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::generated::BinaryDecode;
    use crate::testing::TestHarness;

    #[tokio::test]
    async fn fetch_get_encodes_url_and_limits_without_post_fields() {
        let mut harness = TestHarness::new("host-fetch-get-test");
        let ctx = harness.context();
        let req = tokio::spawn(async move {
            ctx.host()
                .fetch_get("http://127.0.0.1:11434/api/tags", Some(2_500), Some(65_536))
                .await
        });

        let (id, method, payload) = harness.next_host_call().await.expect("host.fetch");
        assert_eq!(method, MethodTag::HostFetch);
        let params = HostFetchParams::decode_binary(&payload).expect("decode HostFetchParams");
        assert_eq!(params.url, "http://127.0.0.1:11434/api/tags");
        assert_eq!(params.timeout_ms, Some(2_500));
        assert_eq!(params.max_bytes, Some(65_536));
        assert_eq!(params.method, None);
        assert_eq!(params.body, None);
        assert_eq!(params.content_type, None);

        harness.reply_host_ok(
            id,
            &HostFetchReply {
                status: 200,
                body: b"{}".to_vec(),
                content_type: Some("application/json".to_owned()),
            },
        );
        let reply = req.await.unwrap().expect("fetch_get reply");
        assert_eq!(reply.status, 200);
        assert_eq!(reply.body, b"{}");
    }

    #[tokio::test]
    async fn fetch_post_encodes_post_method_body_and_content_type() {
        let mut harness = TestHarness::new("host-fetch-post-test");
        let ctx = harness.context();
        let req = tokio::spawn(async move {
            ctx.host()
                .fetch_post(
                    "http://127.0.0.1:11434/api/chat",
                    br#"{"model":"ministral-3:8b"}"#.to_vec(),
                    "application/json",
                    Some(5_000),
                    Some(1_048_576),
                )
                .await
        });

        let (id, method, payload) = harness.next_host_call().await.expect("host.fetch");
        assert_eq!(method, MethodTag::HostFetch);
        let params = HostFetchParams::decode_binary(&payload).expect("decode HostFetchParams");
        assert_eq!(params.url, "http://127.0.0.1:11434/api/chat");
        assert_eq!(params.timeout_ms, Some(5_000));
        assert_eq!(params.max_bytes, Some(1_048_576));
        assert_eq!(params.method.as_deref(), Some("POST"));
        assert_eq!(
            params.body.as_deref(),
            Some(br#"{"model":"ministral-3:8b"}"#.as_slice())
        );
        assert_eq!(params.content_type.as_deref(), Some("application/json"));

        harness.reply_host_ok(
            id,
            &HostFetchReply {
                status: 200,
                body: br#"{"message":{"content":"ok"}}"#.to_vec(),
                content_type: Some("application/json".to_owned()),
            },
        );
        let reply = req.await.unwrap().expect("fetch_post reply");
        assert_eq!(reply.status, 200);
        assert_eq!(reply.body, br#"{"message":{"content":"ok"}}"#);
    }

    #[tokio::test]
    async fn clipboard_write_encodes_params_and_returns_ok_flag() {
        let mut harness = TestHarness::new("host-clipboard-write-test");
        let ctx = harness.context();
        let req = tokio::spawn(async move {
            ctx.host()
                .clipboard_write(HostClipboardParams::Write {
                    id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".to_owned(),
                    kind: "html".to_owned(),
                    text: "hello".to_owned(),
                    html: Some("<b>hello</b>".to_owned()),
                    files: None,
                    mime: None,
                    plain: true,
                    paste: true,
                    target_pid: Some(4242),
                })
                .await
        });

        let (id, method, payload) = harness.next_host_call().await.expect("host.clipboard");
        assert_eq!(method, MethodTag::HostClipboard);
        let params =
            HostClipboardParams::decode_binary(&payload).expect("decode HostClipboardParams");
        assert_eq!(
            params,
            HostClipboardParams::Write {
                id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".to_owned(),
                kind: "html".to_owned(),
                text: "hello".to_owned(),
                html: Some("<b>hello</b>".to_owned()),
                files: None,
                mime: None,
                plain: true,
                paste: true,
                target_pid: Some(4242),
            }
        );

        harness.reply_host_ok(id, &OkReply { ok: true });
        assert_eq!(req.await.unwrap(), Ok(true));
    }
}
