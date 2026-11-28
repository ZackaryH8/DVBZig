const httpz = @import("httpz");

pub fn text(res: *httpz.Response, status: u16, content_type: []const u8, body: []const u8) void {
    res.status = status;
    res.header("Content-Type", content_type);
    res.header("X-Content-Type-Options", "nosniff");
    res.body = body;
}

pub fn json(res: *httpz.Response, status: u16, body: []const u8) void {
    res.status = status;
    res.content_type = .JSON;
    res.header("X-Content-Type-Options", "nosniff");
    res.body = body;
}

pub fn empty(res: *httpz.Response, status: u16) void {
    res.status = status;
    res.header("X-Content-Type-Options", "nosniff");
    res.body = "";
}
