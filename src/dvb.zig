//! Linux DVB hardware: discovering frontends, tuning them, and reading their
//! transport streams.
//!
//! Everything that issues a DVB ioctl or opens a `/dev/dvb` node lives under
//! `dvb/`. Ownership of a frontend is decided elsewhere (`control/`); this layer
//! only does what it is told with the frontend it is handed.

pub const uapi = @import("dvb/uapi.zig");
pub const frontend = @import("dvb/frontend.zig");
pub const signal = @import("dvb/signal.zig");
pub const diagnostics = @import("dvb/diagnostics.zig");
pub const tune = @import("dvb/tune.zig");
pub const demux = @import("dvb/demux.zig");
pub const dvr = @import("dvb/dvr.zig");
pub const tuner_policy = @import("dvb/tuner_policy.zig");
pub const tuner_ports = @import("dvb/tuner_ports.zig");
pub const video = @import("dvb/video.zig");
pub const scanner = @import("dvb/scanner.zig");
pub const epg_harvest = @import("dvb/epg_harvest.zig");
pub const PinnedMuxManager = @import("dvb/PinnedMuxManager.zig");
pub const LiveSession = @import("dvb/LiveSession.zig");
pub const MuxSource = @import("dvb/MuxSource.zig");
pub const PmtCollector = @import("dvb/PmtCollector.zig");
pub const uk_transmitters = @import("dvb/uk_transmitters.zig");

pub const max_frontends = frontend.max_frontends;
pub const max_adapters = frontend.max_adapters;
pub const sys_dvbt = uapi.sys_dvbt;
pub const sys_dvbt2 = uapi.sys_dvbt2;
pub const Text = frontend.Text;
pub const Adapter = frontend.Adapter;
pub const Frontend = frontend.Frontend;
pub const FrontendTelemetry = signal.FrontendTelemetry;
pub const SignalMetrics = signal.SignalMetrics;
pub const UsbDevice = frontend.UsbDevice;
pub const ScanResult = scanner.ScanResult;
pub const ScanTarget = tune.ScanTarget;
pub const max_scan_targets = tune.max_scan_targets;
pub const ScanPlan = tune.ScanPlan;
pub const max_live_pids = demux.max_live_pids;
pub const readMuxBatch = demux.readMuxBatch;
pub const waitReadable = demux.waitReadable;
pub const VideoCodec = video.VideoCodec;
pub const isRandomAccessPoint = video.isRandomAccessPoint;
pub const readFrontendTelemetry = signal.readFrontendTelemetry;
pub const ScanProgress = scanner.ScanProgress;
pub const ScanPhase = scanner.ScanPhase;
pub const ScanSummary = scanner.ScanSummary;
pub const ScanObserver = scanner.ScanObserver;
pub const EpgProgress = epg_harvest.EpgProgress;
pub const EpgSummary = epg_harvest.EpgSummary;
pub const EpgObserver = epg_harvest.EpgObserver;
pub const epg_dwell_seconds = epg_harvest.epg_dwell_seconds;
pub const discover = frontend.discover;
pub const positionKey = frontend.positionKey;
pub const TunerMode = tuner_policy.Mode;
pub const TunerSystems = tuner_policy.Systems;
pub const frontendSupports = frontend.frontendSupports;
pub const openFrontendForUse = frontend.openFrontendForUse;
pub const scanUkUhf = scanner.scanUkUhf;
pub const scanUkUhfOnFrontend = scanner.scanUkUhfOnFrontend;
pub const refreshEpgOnFrontend = epg_harvest.refreshEpgOnFrontend;
pub const logDiagnostics = diagnostics.logDiagnostics;
pub const legacyTypeName = diagnostics.legacyTypeName;
pub const deliverySystemName = diagnostics.deliverySystemName;

test {
    _ = uapi;
    _ = frontend;
    _ = signal;
    _ = diagnostics;
    _ = tune;
    _ = demux;
    _ = dvr;
    _ = tuner_policy;
    _ = tuner_ports;
    _ = video;
    _ = scanner;
    _ = epg_harvest;
    _ = PinnedMuxManager;
    _ = LiveSession;
    _ = MuxSource;
    _ = PmtCollector;
    _ = uk_transmitters;
}
