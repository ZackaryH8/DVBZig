//! MPEG transport stream and DVB service information (PSI/SI) parsing.
//!
//! The parts, lowest level first: `ts` (packets, sections, CRC), `text` and
//! `time` (DVB field encodings), `catalogue` and `eit` (the decoded tables),
//! `EitSchedule` (which parts of the schedule have arrived whole), and
//! `Parser`, which turns a stream of packets into those tables.

pub const ts = @import("psi/ts.zig");
pub const text = @import("psi/text.zig");
pub const time = @import("psi/time.zig");
pub const catalogue = @import("psi/catalogue.zig");
pub const eit = @import("psi/eit.zig");
pub const EitSchedule = @import("psi/EitSchedule.zig");
pub const Parser = @import("psi/Parser.zig");
const uk_huffman = @import("psi/uk_huffman.zig");

pub const packet_size = ts.packet_size;
pub const Text = text.Text;
pub const Service = catalogue.Service;
pub const Catalogue = catalogue.Catalogue;
pub const TimestampText = time.TimestampText;
pub const EventText = eit.EventText;
pub const EventDescription = eit.EventDescription;
pub const EitEvent = eit.EitEvent;
pub const Crid = eit.Crid;
pub const TableProgress = ts.TableProgress;

test {
    _ = ts;
    _ = text;
    _ = time;
    _ = catalogue;
    _ = eit;
    _ = EitSchedule;
    _ = Parser;
    _ = uk_huffman;
}
