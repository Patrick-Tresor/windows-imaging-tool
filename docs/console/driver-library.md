# Driver Library tab

[Back to the README](../../README.md)

**Add a driver pack...** opens one window with two choices. **From Dell, HP or Lenovo** searches the
vendors' driver pack catalogs for a model, SKU or machine type (type it, **Search** or Enter); pick the
pack and **Download**: it downloads, checks, extracts and registers it, with the progress in its row.
**One I already have** imports a pack you have (folder, .cab or .zip). Type in the cells to change how PCs are matched (SKU, machine type, model,
pattern): a row is saved by itself when you press Enter or click another row (there is no Save button).
Right-click a row for **Remove row** (or press Delete; the driver files stay on disk), and while a
download shows in its model's row, **What happened** or **Clear the message** (the same menu as on
Images and Computers). To import, type the model (Latitude 5521, HP EliteBook 840 G8): the maker is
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
