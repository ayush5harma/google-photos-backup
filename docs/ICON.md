# App icon

The mark is a camera aperture folded from paper: six blades around a hexagonal opening. Each blade has two facets, and the one tucked under its neighbour is in shade, which is what makes the wheel read as folded and turning. The colours run once round the wheel, from mint through turquoise, sky, blue and lavender to orchid: the palette the app has used since its first icon. The tile is black.

The folded-facet treatment on a black tile follows the icon of [Eider](https://github.com/ayush5harma/eider), a sibling project, so the two sit together in a Dock. The subject and the palette are this app's own. The icon evokes photography; it does not imply Apple or Google affiliation.

## Source

`scripts/draw-icon.swift` is the source of truth. It draws the mark from a few numbers (the radius of the wheel, the radius of the opening, the palette) and writes every checked-in copy:

```sh
swift scripts/draw-icon.swift
```

| File | What it is |
| --- | --- |
| `docs/app-icon.png`, `docs/app-icon-dark.png` | 1024-pixel masters with a transparent margin, used by the macOS build, the README and the site |
| `Android/app/src/main/res/drawable/app_icon.png`, `drawable-night/app_icon.png` | the same tiles at 512 pixels, for the header inside the app |
| `Android/app/src/main/res/drawable/launcher_mark.png` | the mark alone, sized to stay inside the part of an adaptive icon that no launcher mask cuts |
| `Windows/GooglePhotosBackup.App/Assets/app-icon.ico`, `app-icon-dark.ico` | 16, 24, 32, 48, 64, 128 and 256 pixels, each drawn at its own size with the tile out to the edge |

Do not edit those files by hand: change the script and run it again.

## The two appearances

Both tiles are black. The dark one is slightly deeper and its colours are held back to 88%, so the icon does not glare in a dark Dock or title bar.

- macOS: the build turns the masters into `AppIcon-light.png`, `AppIcon-dark.png` and a full-resolution ICNS (`scripts/build-app.sh`, through `scripts/make-icon.swift`). Finder and the app before launch show the light one; the running app sets its Dock image from its effective appearance.
- Windows: Explorer and the executable use `app-icon.ico`; the title bar follows the window theme.
- Android: the adaptive icon is the mark on `launcher_background` (`values/colors.xml` and `values-night/colors.xml`).

## After changing it

Look at the result before committing: the 1024-pixel masters in both appearances, the 32 and 16 pixel entries of the ICO (below 48 pixels the script leaves out the facet highlights, which are thinner than a pixel there), and the Android mark under a circular mask.
