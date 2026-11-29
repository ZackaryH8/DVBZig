# Local receiver font

Drop font files you are licensed to use here, named:

- `regular.woff2` (or `.ttf` / `.otf`) — normal text
- `bold.woff2` (or `.ttf` / `.otf`) — medium and bold text (optional;
  without it bold is emboldened from the regular file)

Then rebuild the TV client (`npm run build:tv`). The Android app does not
package these files unless you build it with `-PbundleLocalFonts`, for an
APK that stays on your own devices. Everything in this folder
except this README is git-ignored, so the font is never committed or
published. Without these files the TV uses the bundled Source Sans 3.
