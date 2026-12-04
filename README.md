![niftiview_logo_transparent_clean_small](https://github.com/user-attachments/assets/f1b09534-27bd-4895-af36-489edbda0e30)

NiftiView is a medical 3D image viewer **made for amateurs** 👨, **clinicians** 👩‍⚕️, **scientists** 👨‍🔬 and **coders** 👩‍💻

**Highlight features** for each user group are

- 👨 **Drag&Drop** to easily **view multiple** 3D images in a **beautiful layout**, natively or **in the browser** (nothing leaves your machine)
- 👩‍⚕️ **Shortcuts** to quickly set up **optimal contrasts** by intensity windowing (right-drag) and **histogram equalization**
- 👨‍🔬 **Overlays, atlases and annotations** (crosshair, colorbar, titles...) exported as **PNG or SVG** to create **publication-ready figures**
- 👩‍💻 Usable via **Python and Command Line Interface**: the app installs the `niftiview` command, which draws the exact same pictures

[![NiftiView: drop files, set the contrast, add an atlas, export an SVG. Click to try it in your browser](tests/niftiview.avif)](https://codingfisch.github.io/niftiview-app/)

Supports NIfTI (`.nii`, `.nii.gz`, `.nii.zst`, `.hdr`/`.img`), Analyze and DICOM.

Use it [in the browser](https://codingfisch.github.io/niftiview-app/) or install it:

## Installation 🛠️
<details>
<summary><b>Windows</b></summary>

```powershell
irm https://github.com/codingfisch/niftiview-app/releases/latest/download/install.ps1 | iex
```
This adds NiftiView to the Start menu, opens `.nii` files on double-click and installs the `niftiview` command.
Or [download](https://github.com/codingfisch/niftiview-app/releases) `niftiview-gui` and run it with `--install`. Uninstall: `--uninstall`.
</details>

<details>
<summary><b>Linux</b></summary>

```bash
curl -fsSL https://github.com/codingfisch/niftiview-app/releases/latest/download/install.sh | sh
```
This adds NiftiView to your app menu, opens `.nii` files on double-click and installs the `niftiview` command.
Or [download](https://github.com/codingfisch/niftiview-app/releases) `niftiview-gui` and run it with `--install`. Uninstall: `--uninstall`.
</details>

<details>
<summary><b>macOS</b></summary>

No installer yet. [Download](https://github.com/codingfisch/niftiview-app/releases) `niftiview-gui`, `chmod +x` it and allow it in System Settings > Privacy & Security (unsigned), or use the browser viewer 🌐.
</details>

## Usage 💡
Drop files on the window or run `niftiview-gui 'data/sub-*/anat/*T1w.nii.gz'` to view them in a grid.

| key | does |
|---|---|
| `a` / `c` / `s` / `l` | axial / coronal / sagittal / next layout |
| arrows, wheel, two-finger drag | move through the slices |
| right-drag (touch: hold, then drag), `e` | intensity window, histogram equalization |
| `m` / `o` | next colormap / add overlay |
| double-click or double-tap / Esc | single image / back to grid |
| `p` | sidebar |
| Ctrl+S | export PNG / SVG |

All shortcuts: `niftiview-gui --help`. Templates and atlases (e.g. ch2, AAL3) download on first use.
