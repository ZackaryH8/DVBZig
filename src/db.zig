//! SQLite persistence: the channel catalogue, guide, settings, accounts and
//! playlists.
//!
//! `Database` is one connection. Its queries live in one file per domain
//! (`users`, `sessions`, `settings`, `catalogue`, `epg`, `playlists`, `tuners`)
//! and are re-exported as `Database` methods, so callers only ever see
//! `database.listChannels()`.

const c = @import("db/sqlite.zig");
const statement = @import("db/statement.zig");
const schema = @import("db/migrations.zig");
pub const users = @import("db/users.zig");
pub const sessions = @import("db/sessions.zig");
pub const settings = @import("db/settings.zig");
pub const catalogue = @import("db/catalogue.zig");
pub const epg = @import("db/epg.zig");
pub const playlists = @import("db/playlists.zig");
pub const tuners = @import("db/tuners.zig");
pub const backup = @import("db/backup.zig");
pub const scan_targets = @import("db/scan_targets.zig");
const test_fixtures = @import("db/test_fixtures.zig");
pub const Database = @import("db/Database.zig");

pub const Error = Database.Error;
pub const User = users.User;
pub const Role = users.Role;
pub const UserAccount = users.UserAccount;
pub const EpgRefreshMode = settings.EpgRefreshMode;
pub const AppSettings = settings.AppSettings;
pub const Multiplex = catalogue.Multiplex;
pub const KnownMultiplex = catalogue.KnownMultiplex;
pub const KnownChannel = catalogue.KnownChannel;
pub const PlaylistKind = playlists.PlaylistKind;
pub const PlaylistNumbering = playlists.PlaylistNumbering;
pub const PlaylistMember = playlists.PlaylistMember;
pub const PlaylistInput = playlists.PlaylistInput;
pub const Playlist = playlists.Playlist;
pub const StreamChannel = catalogue.StreamChannel;
pub const ChannelAlternate = catalogue.ChannelAlternate;
pub const DeliverySystem = catalogue.DeliverySystem;
pub const CatalogueCounts = catalogue.CatalogueCounts;
pub const SignalSampleInput = tuners.SignalSampleInput;
pub const SignalSample = tuners.SignalSample;
pub const TunerPin = tuners.TunerPin;
pub const ManualMultiplex = scan_targets.ManualMultiplex;
pub const EpgSource = epg.EpgSource;
pub const EpgProgramme = epg.EpgProgramme;

test {
    _ = c;
    _ = statement;
    _ = schema;
    _ = users;
    _ = sessions;
    _ = settings;
    _ = catalogue;
    _ = epg;
    _ = playlists;
    _ = tuners;
    _ = backup;
    _ = scan_targets;
    _ = test_fixtures;
    _ = Database;
}
