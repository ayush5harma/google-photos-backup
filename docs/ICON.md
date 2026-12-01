# App icon

The mark is a camera aperture folded from paper: six blades around a hexagonal opening. Each blade has two facets, and the one tucked under its neighbour is in shade, which is what makes the wheel read as folded and turning. The colours are a dawn sky: peach, rose, pink, violet, indigo and morning blue, once round the wheel. The tile follows the appearance, white paper in light mode and black in dark mode, and the opening shows the tile through.

The folded-facet treatment follows the icon of [Eider](https://github.com/ayush5harma/eider), a sibling project, so the two sit together in a Dock. The subject, the palette and the light tile are this app's own. The owner chose the dawn palette and asked for the light tile on 2026-12-02, from six palettes drawn side by side. The icon evokes photography; it does not imply Apple or Google affiliation.

## Source

`scripts/draw-icon.swift` is the source of truth. It draws the mark from a few numbers (the radius of the wheel, the radius of the opening, one hue per blade) and writes every checked-in copy:

```sh
swift scripts/draw-icon.swift
```

| File | What it is |
| --- | --- |
| `docs/app-icon.png`, `docs/app-icon-dark.png` | 1024-pixel masters with a transparent margin, used by the macOS build, the README and the site |
| `Android/app/src/main/res/drawable/app_icon.png`, `drawable-night/app_icon.png` | the same tiles at 512 pixels, for the header inside the app |
| `Android/app/src/main/res/drawable/launcher_mark.png`, `drawable-night/launcher_mark.png` | the mark alone, sized to stay inside the part of an adaptive icon that no launcher mask cuts |
| `Windows/GooglePhotosBackup.App/Assets/app-icon.ico`, `app-icon-dark.ico` | 16, 24, 32, 48, 64, 128 and 256 pixels, each drawn at its own size with the tile out to the edge |
| `iOS/PhotosBackup/Assets.xcassets/AppIcon.appiconset/AppIcon.png`, `AppIcon-dark.png` | opaque 1024-pixel squares with the tile's fill out to every edge and no rim: iOS cuts the corners itself and rejects an alpha channel |
| `iOS/PhotosBackup/Assets.xcassets/AppMark.imageset/AppMark.png`, `AppMark-dark.png` | the macOS tile at 300 pixels, for the welcome guide and About |

Do not edit those files by hand: change the script and run it again.

## The two appearances

The light tile is white and the dark tile is black. Each has its own tones for the same six hues: fuller on white, because pale facets vanish against a pale tile, and held back to 93% brightness on black, so the icon does not glare in a dark Dock or title bar. On white the tile's lower edge is drawn in, or it would melt into a white window.

- macOS: the build turns the masters into `AppIcon-light.png`, `AppIcon-dark.png` and a full-resolution ICNS (`scripts/build-app.sh`, through `scripts/make-icon.swift`). Finder and the app before launch show the light one; the running app sets its Dock image from its effective appearance.
- Windows: Explorer and the executable use `app-icon.ico`; the title bar follows the window theme.
- iOS: the asset catalog carries the light and the dark icon, and iOS picks by the Home Screen's appearance.
- Android: the adaptive icon is the mark on `launcher_background`, light by day and black at night (`values/colors.xml` and `values-night/colors.xml`, with the matching mark in `drawable` and `drawable-night`).

## After changing it

Look at the result before committing: the 1024-pixel masters in both appearances, the 32 and 16 pixel entries of the ICO (below 48 pixels the script leaves out the facet highlights, which are thinner than a pixel there), and both Android marks under a circular mask on their backgrounds. On a white tile, check 16 pixels on a white background: the tile nearly disappears there and the mark has to carry the icon alone.
