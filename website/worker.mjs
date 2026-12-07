// ShootCal Backup moved to https://shootcal.com/backup/ (Ryan, 2026-12-07).
// Keep backup.shootcal.com and drivesyncapp.com forwarding cleanly with path preservation.
const TARGET_ORIGIN = "https://shootcal.com";

export default {
  fetch(request) {
    const url = new URL(request.url);
    const path = url.pathname.replace(/\/+$/, "").toLowerCase();
    let dest = "/backup/";
    if (path === "/setup" || path.startsWith("/setup/")) {
      dest = "/backup/setup/";
    } else if (path === "/privacy" || path.startsWith("/privacy/")) {
      dest = "/backup/privacy/";
    }
    return Response.redirect(`${TARGET_ORIGIN}${dest}${url.search}`, 301);
  }
};
