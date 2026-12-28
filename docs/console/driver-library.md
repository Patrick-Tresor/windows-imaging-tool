# Driver Library tab

[Back to the README](../../README.md)

## PCs from any manufacturer

Every PC deploys, whatever its maker (Acer, ASUS, Microsoft Surface, Fujitsu, Dynabook...), even with no pack in
the library:

- **Its disk** — WinPE finds the disk with the stick's WinPE drivers (`Drivers\_WinPE`, such as Intel RST/VMD).
  When the model has no pack, the deploy adds to Windows only the WinPE drivers made for a device this PC has,
  so Windows can start from that disk. Nothing else from other makers' packs goes in.
- **Everything else** — First boot asks Windows Update for the PC's missing drivers (chipset, graphics, network,
  audio...) and installs them before the applications, for up to 20 minutes. It searches Windows Update itself,
  not a WSUS server, so the PC needs internet access then. The result is in `C:\Windows\Temp\FirstBoot.log`.
  A PC with its own pack in the library skips this.

For a model Windows Update doesn't cover well, add a pack as below: the pack is then used instead.

## Automatic import for any manufacturer

Opening or refreshing **Driver Library** looks for sources in `DriverSources` under the content root.
Restrict write access to trusted administrators. Anyone who can change this folder can supply drivers
to deployed PCs. Use signed x64 drivers for the target Windows version.

- **From a working PC** — Run the following once per model from an elevated Windows PowerShell
  prompt in the project folder on a clean reference PC with access to the share.
  ```powershell
  .\src\Export-DriverSource.ps1 -ContentRoot '\\CONSOLE\Imager'
  ```
  This publishes the PC's manufacturer, model and entire third-party driver store, including unused
  and peripheral drivers. Review the export before refreshing the console.
- **From a local pack** — Put a folder named `book`, `book.zip` or `book.cab` in `DriverSources`.
  Add `book.json` alongside it containing `{"maker":"Acer","model":"Example Book"}`.
  Use the exact manufacturer and model reported by the PC. Choose a unique filename per model.
- **From a download** — Put only the JSON file in that folder. Include a direct HTTPS ZIP or CAB
  link and the expected SHA-256 from a trusted source. Replace the example values below.
  ```json
  {"maker":"Acer","model":"Example Book","url":"https://example.org/book.zip","sha256":"<64 hexadecimal characters>"}
  ```

Each valid source queues its model even before a PC checks in. A source takes priority over a built-in
catalog. Keep one source per manufacturer and model. Existing installed packs, inbox-only rows and VMs
are skipped. A failed attempt is normally retried after 24 hours. The console checks the digest of
downloads and requires INF files before registration. It does not run installers or verify every
driver's signature during import. Rebuild offline media after import.

## Manual import and vendor search

**Add a driver pack...** opens one window with two choices. **From Dell, HP or Lenovo** searches the
vendors' driver pack catalogs for a model, SKU or machine type (type it, **Search** or Enter); pick the
pack and **Download**: it downloads, checks, extracts and registers it, with the progress in its row.
**Import from any manufacturer** accepts a folder, .cab or .zip containing extracted Windows drivers.

1. On a representative PC, run `Get-CimInstance Win32_ComputerSystem | Select-Object Manufacturer, Model` in PowerShell.
2. Enter both values exactly, including corporate suffixes. For example, use **Microsoft Corporation**
   and **Surface Laptop 5** if those are the reported values. For missing fields, check **Vendor** and **Name**
   in `Win32_ComputerSystemProduct`.
3. Select the manufacturer's signed x64 INF drivers for the target Windows version. Extract installer packages
   before import. Rebuild offline USB media with the model selected.
4. If WinPE needs network or storage drivers, put suitable boot drivers in `Drivers\_WinPE\<Manufacturer>-WinPE`
   and rebuild the media. Without a model entry or configured fallback, that folder is added to Windows whole;
   otherwise only the WinPE drivers for this PC's devices are, and Windows Update adds the rest at first boot.
5. For vendor utilities, check the **Makers** field in Apps and Tasks. Use the name shown in the console
   or a specific wildcard such as `ASUSTeK*`. Test a representative PC before wider deployment.

Type in the cells to change how PCs are matched (SKU, machine type, model,
pattern): a row is saved by itself when you press Enter or click another row (there is no Save button).
Right-click a row for **Remove row** (or press Delete; the driver files stay on disk), and while a
download shows in its model's row, **What happened** or **Clear the message** (the same menu as on
Images and Computers). For Dell, HP and Lenovo you can leave Manufacturer blank and enter a model such as Latitude 5521 or HP EliteBook 840 G8. The maker is
read from the model or the pack's name, and its SKUs (Dell, HP) or machine types
(Lenovo, `20FR`) from the maker's catalog. A model the catalog doesn't know is
matched by name.
**Newer driver packs**: each time the page opens, the Dell, HP and Lenovo catalogs (read from the
cache, downloaded at most once a day) are checked in the background for packs newer than the ones the
library downloaded. Such a row's Status says **Newer pack: A12, 2026-11-02** (point at it for the version
you have), and a blue bar above the library lists them with an **Update** button that downloads them
all. The old drivers stay until the new ones are
extracted. Packs imported by hand are not checked.
**Missing driver files**: the same check finds, in its maker's catalog (by SKU, machine type, then
model), the pack of every Dell, HP or Lenovo row whose folder is missing or holds no drivers, and
downloads it by itself; the row shows the download. Each pack is tried at most once a day, so a
failed download is not started again on every refresh (the row keeps its reason; right-click
**What happened**). A model its maker's catalog doesn't have keeps **Missing folder**: point at it
for why, and import the pack by hand. Virtual machines (Hyper-V, VMware...) need no pack: they are
not listed.
**Not in library**: models PCs were deployed with that had no pack (the maker fallback, inbox drivers only,
or a catalog entry whose folder is missing), and models whose agent checks in with no pack in the library
(seen before they are reimaged), show as rows of their own at the top, with **Not in library (1 PC)** or **(N PCs)** in the
Status column (point at it for which PCs). For Dell, HP and Lenovo the same background check finds their
pack and downloads it by itself, once a day at most, as for missing driver files. Right-click such a row for
**No pack needed** when the model's inbox drivers are enough (an HP Pavilion: HP's packs cover business models
only).

You can also extract a pack into `Drivers\<Maker>\<Model>` and add a line to `driver-catalog.json` by hand.
Find a PC's identity in WinPE with `Get-HardwareIdentity`.
