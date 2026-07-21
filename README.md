# BCD Memory Tools — WHEA BadPages Manager

*Русская версия ниже / Russian version below — see [Русский](#русский)*

## English

A PowerShell tool to exclude known-bad RAM pages (found by tools like
MemTest86+) from Windows' use, by writing directly to the registry-based
WHEA `BadPages` list — instead of `bcdedit /set {badmemory} badmemoryexclude`,
which has a command-line length limit that breaks down for large PFN lists.

Applies to **Windows 10 2004+ (build 19042+) and Windows 11**, where bad-page
exclusion moved from the BCD `{badmemory}` element to the registry.

### Usage

1. Run MemTest86+ (or another tool that reports bad PFNs) and collect the
   list of failing physical addresses / PFNs.
2. Put them into `config\memory_ranges.json` as a single space-separated
   hex string:

   ```json
   {
       "pfns": "0x26D641 0x26D642 0x26D643 0x26D663 0x26D67B"
   }
   ```

   Duplicates and gaps are fine — paste the raw MemTest86+ output as-is.

3. Launch `run_as_admin.bat` (or run `BlockBadMemory.ps1` from an elevated
   PowerShell prompt).
4. Choose **1** to add the range from `config\memory_ranges.json`.
5. **Reboot** — the exclusion only takes effect after a restart.

#### Menu options

| # | Action |
|---|---|
| 1 | Add the PFN range from `config\memory_ranges.json` to `BadPages` |
| 2 | Remove **all** entries from `BadPages` (clears the exclusion list) |
| 3 | Show current status (count, lowest/highest excluded PFN) |
| 4 | Restore `BadPages` from a previous backup |
| 0 | Exit |

### What it does

- Reads/writes `HKLM\SYSTEM\CurrentControlSet\Control\WHEA\BadPages`
  (`REG_BINARY`): a flat array of 8-byte little-endian `UInt64` Page Frame
  Numbers (PFNs), one per excluded 4&nbsp;KB physical page.
- Automatically backs up the previous value (as raw bytes) before every write,
  to `C:\BadPagesBackup\`, so you can roll back if anything looks wrong after
  a reboot.
- Merges new PFNs into the existing list — it never overwrites or clears
  previous entries on its own (see [Does it clear old entries?](#does-it-clear-old-entries)).

### Files

| File | Purpose |
|---|---|
| `BlockBadMemory.ps1` | Main script (interactive menu). Requires admin rights. |
| `run_as_admin.bat` | Convenience launcher that runs the script elevated. |
| `config\memory_ranges.json` | Input file: the PFN list to exclude (you edit this). |
| `config\BadPages_golden.bin` | Trusted snapshot of `BadPages`, saved via menu option 6. Used by the boot-time auto-restore. |
| `RestoreBadPagesOnBoot.ps1` | Checked at every boot by the Scheduled Task; re-applies the golden snapshot if `BadPages` is missing/altered. |
| `Install-StartupTask.ps1` | Registers/removes the Scheduled Task that runs the script above. |
| `backup/`, `logs/` | Reserved working directories. |

### Boot-time auto-restore (surviving BIOS resets, registry cleaners, System Restore, etc.)

`BadPages` can be wiped by things outside this tool's control: a CMOS/BIOS
reset, a registry-cleaning utility, antivirus remediation, System Restore,
or a Windows reinstall. Since this is a plain registry value with no
service keeping it "alive", nothing detects that loss on its own - so this
project adds an opt-in watchdog:

1. **Save a golden snapshot** (menu option **6**) once you're happy with
   the current `BadPages` contents. This copies the raw bytes to
   `config\BadPages_golden.bin`. Only this explicit action updates that
   file - normal add/remove operations (options 1-3) never touch it, so
   an accidental bad write can't silently become the new "trusted" state.
2. **Install the watchdog** (menu option **7**). This registers a
   Scheduled Task (`BCDMemoryTools-RestoreBadPagesOnBoot`) with the
   **"At system startup"** trigger, running as `SYSTEM` with highest
   privileges, before any user logs on. This is the earliest autostart
   mechanism Windows officially supports - earlier than any service,
   logon script, or `Run` key.
3. On every boot, the task compares the live registry value against the
   golden snapshot, byte for byte. If they differ (including "value is
   completely gone"), it backs up whatever was there, rewrites `BadPages`
   from the golden snapshot, and logs the result to
   `logs\RestoreBadPagesOnBoot.log` (plus a Windows Application-log
   event).

#### Why this can't be "instant" - a hard OS limitation, not a design shortcut

The kernel reads `WHEA\BadPages` exactly **once**, very early in boot,
while the memory manager is initializing - before Plug-and-Play, before
the Service Control Manager, before Task Scheduler even exists as a
running process. That means:

- **No autostart mechanism can restore the exclusion for the boot that's
  already in progress.** By the time *any* userland process runs -
  including a Scheduled Task set to "At system startup" - the kernel has
  already built its memory map for this session, for better or worse.
- What the watchdog *can* do is make sure the registry value is correct
  again **for the next reboot**. It deliberately does **not** force an
  automatic reboot - it writes a clear warning to the log (and an
  Application event) so you decide when to restart. Rebooting a machine
  automatically and unattended, especially one you're actively trying to
  protect from instability, is a bigger risk than a delayed exclusion.
- The only mechanism that could theoretically act earlier than Task
  Scheduler is a boot-start kernel driver. This project intentionally
  does not include one: it would need a WHQL/EV code-signing certificate
  and kernel-level testing per Windows build to validate safely, which is
  out of scope for a registry-management utility. The Scheduled Task
  approach is the earliest **supported** option.

#### Managing the watchdog

| Menu option | Action |
|---|---|
| 6 | Save the current `BadPages` value as the golden snapshot |
| 7 | Install the startup Scheduled Task |
| 8 | Remove the startup Scheduled Task |
| 9 | Show whether the task is installed, and its last run result |

You can also drive it directly: `.\Install-StartupTask.ps1 -Install`,
`-Uninstall`, or `-Status`.

### How the range is computed

The script does **not** exclude only the exact PFNs listed in
`config\memory_ranges.json`. Instead it:

1. Parses every hex token in `pfns`.
2. Takes the **minimum** and **maximum** PFN found.
3. Pads that range by **2 pages** on each side (a safety margin — memory
   cells adjacent to a confirmed-bad address are statistically more likely
   to be marginal too, and this also smooths over small reporting gaps in
   MemTest86's output).
4. Excludes the full **contiguous range** from `min - 2` to `max + 2`.

Example: input PFNs spanning `0x26D641`–`0x26D67F` produces an excluded
range of `0x26D63F`–`0x26D681`.

To change the padding, edit `$PadPages` near the top of the script.

### Does it clear old entries?

**No.** Adding a range (option 1) is a merge:

1. Reads the current `BadPages` list from the registry.
2. Computes the new range from `config\memory_ranges.json`.
3. Skips PFNs already present.
4. Writes back the **union** of old + new entries, sorted and de-duplicated.

Running the script multiple times with different `memory_ranges.json`
contents accumulates exclusions — nothing is lost between runs.

The **only** way to clear the list is menu option **2 ("Remove ALL
entries")**, which requires explicit `Y` confirmation and still takes a
backup first.

### Safety features

- **Confirmation prompts** before any registry write.
- **Automatic backup** (raw bytes, via `[System.IO.File]::WriteAllBytes`)
  before every add/remove, with a `.novalue` marker if no prior value
  existed (so restore knows to delete rather than write empty).
- **Restore-on-failure**: if a write fails partway, the script automatically
  restores the pre-write backup.
- **Read-back verification**: after writing, the script re-reads the
  registry and confirms the entry count matches what was intended.
- **Range size sanity check**: refuses ranges larger than ~4 GB worth of
  pages, to avoid accidentally hanging on a malformed range.
- **Format guard**: refuses to touch the registry value if its existing
  byte length isn't a multiple of 8 (unexpected/foreign format).

### Important caveats

- `BadPages` is normally populated automatically by Windows' Predictive
  Failure Analysis (PFA) from real ECC-reported errors. Manually seeding it
  from MemTest86+ results is a **community practice, not an
  officially documented Microsoft workflow**. It has matched observed
  real-world data during verification, but Microsoft gives no guarantee of
  behavior.
- A large, scattered bad-page list (thousands of pages) usually indicates a
  genuinely failing DIMM. Software exclusion is a **workaround**, not a
  fix — consider testing/replacing the module.
- Changes require a **reboot** to take effect.
- This modifies a live, kernel-read registry value — review the script
  before running it on a system you can't easily recover.

### Requirements

- Windows 10 build 19042+ or Windows 11
- PowerShell run as Administrator
- `config\memory_ranges.json` present (for option 1)

---

## Русский

PowerShell-инструмент для исключения заведомо неисправных страниц ОЗУ
(найденных, например, программой MemTest86) из использования Windows —
путём прямой записи в список `BadPages` в реестре (WHEA), вместо
`bcdedit /set {badmemory} badmemoryexclude`, у которого есть ограничение
на длину командной строки, ломающееся на больших списках PFN.

Применимо к **Windows 10 2004+ (сборка 19042+) и Windows 11**, где
исключение плохих страниц памяти переехало из элемента BCD `{badmemory}`
в реестр.

### Использование

1. Запустите MemTest86+ (или другой инструмент, сообщающий проблемные PFN)
   и соберите список неисправных физических адресов/PFN.
2. Поместите их в `config\memory_ranges.json`, в виде одной строки
   hex-значений через пробел:

   ```json
   {
       "pfns": "0x26D641 0x26D642 0x26D643 0x26D663 0x26D67B"
   }
   ```

   Дубликаты и разрывы допустимы — можно вставить сырой вывод MemTest86+
   как есть.

3. Запустите `run_as_admin.bat` (или `BlockBadMemory.ps1` из PowerShell,
   запущенного от имени администратора).
4. Выберите пункт **1**, чтобы добавить диапазон из
   `config\memory_ranges.json`.
5. **Перезагрузите компьютер** — исключение вступает в силу только после
   перезагрузки.

#### Пункты меню

| № | Действие |
|---|---|
| 1 | Добавить диапазон PFN из `config\memory_ranges.json` в `BadPages` |
| 2 | Удалить **все** записи из `BadPages` (полностью очищает список исключений) |
| 3 | Показать текущий статус (количество, минимальный/максимальный исключённый PFN) |
| 4 | Восстановить `BadPages` из предыдущей резервной копии |
| 0 | Выход |

### Что делает скрипт

- Читает/пишет `HKLM\SYSTEM\CurrentControlSet\Control\WHEA\BadPages`
  (`REG_BINARY`): плоский массив 8-байтовых little-endian `UInt64` —
  номеров физических страниц (PFN, Page Frame Number), по одному на каждую
  исключённую страницу памяти размером 4 КБ.
- Перед каждой записью автоматически делает резервную копию предыдущего
  значения (в виде сырых байт) в `C:\BadPagesBackup\`, чтобы можно было
  откатиться, если после перезагрузки что-то пойдёт не так.
- Объединяет новые PFN с уже существующим списком — самостоятельно никогда
  не перезаписывает и не очищает предыдущие записи (см.
  [Очищает ли скрипт предыдущие BadPages?](#очищает-ли-скрипт-предыдущие-badpages)).

### Файлы

| Файл | Назначение |
|---|---|
| `BlockBadMemory.ps1` | Основной скрипт (интерактивное меню). Требует прав администратора. |
| `run_as_admin.bat` | Удобный лаунчер, запускающий скрипт с повышенными правами. |
| `config\memory_ranges.json` | Входной файл: список PFN для исключения (редактируется вами). |
| `backup/`, `logs/` | Служебные рабочие директории. |

### Как вычисляется диапазон

Скрипт исключает **не только** те конкретные PFN, что перечислены в
`config\memory_ranges.json`. Вместо этого он:

1. Разбирает каждый hex-токен из поля `pfns`.
2. Находит **минимальный** и **максимальный** PFN из списка.
3. Расширяет этот диапазон на **2 страницы** в каждую сторону (защитный
   запас — ячейки памяти, соседние с подтверждённо неисправным адресом,
   статистически тоже с большей вероятностью деградируют, а заодно это
   сглаживает мелкие разрывы в самом выводе MemTest86+).
4. Исключает весь получившийся **сплошной диапазон** от `min - 2` до
   `max + 2`.

Пример: входные PFN в диапазоне `0x26D641`–`0x26D67F` дадут итоговый
исключённый диапазон `0x26D63F`–`0x26D681`.

Чтобы изменить величину отступа, отредактируйте `$PadPages` в начале
скрипта.

### Очищает ли скрипт предыдущие BadPages?

**Нет.** Добавление диапазона (пункт 1) — это слияние (merge):

1. Считывает текущий список `BadPages` из реестра.
2. Вычисляет новый диапазон из `config\memory_ranges.json`.
3. Пропускает те PFN, которые уже присутствуют в списке.
4. Записывает обратно **объединение** старых и новых записей,
   отсортированное и без дубликатов.

При многократном запуске скрипта с разным содержимым
`memory_ranges.json` исключения накапливаются — между запусками ничего не
теряется.

**Единственный** способ очистить список — пункт меню **2 ("Remove ALL
entries")**, который требует явного подтверждения `Y` и всё равно
предварительно делает резервную копию.

### Механизмы защиты

- **Подтверждение** перед любой записью в реестр.
- **Автоматический бэкап** (сырые байты через
  `[System.IO.File]::WriteAllBytes`) перед каждым добавлением/удалением,
  с маркером `.novalue`, если предыдущего значения не существовало (чтобы
  восстановление знало, что нужно удалить значение, а не записать пустое).
- **Восстановление при сбое**: если запись прерывается на середине, скрипт
  автоматически восстанавливает бэкап, сделанный перед записью.
- **Проверка чтением**: после записи скрипт заново читает реестр и
  сверяет количество записей с ожидаемым.
- **Проверка размера диапазона**: отказывается обрабатывать диапазоны
  больше ~4 ГБ страниц, чтобы не зависнуть на случайно некорректном
  диапазоне.
- **Проверка формата**: отказывается трогать значение реестра, если его
  текущая длина в байтах не кратна 8 (неожиданный/чужой формат).

### Важные оговорки

- `BadPages` в норме заполняется автоматически механизмом Predictive
  Failure Analysis (PFA) на основе реальных ошибок ECC. Ручное заполнение
  этого значения на основе результатов MemTest86+ — это **практика
  сообщества, а не официально задокументированный способ работы от
  Microsoft**. В ходе проверки она совпадала с реальными данными системы,
  но Microsoft не даёт никаких гарантий поведения.
- Большой, разрозненный список плохих страниц (тысячи страниц) обычно
  говорит о реально деградирующем модуле памяти (DIMM). Программное
  исключение — это **временное решение**, а не починка; стоит
  протестировать/заменить модуль.
- Изменения вступают в силу только после **перезагрузки**.
- Скрипт модифицирует значение реестра, которое читает ядро ОС "вживую" —
  прежде чем запускать его на системе, которую сложно быстро восстановить,
  проверьте код сами.

### Требования

- Windows 10 сборка 19042+ или Windows 11
- PowerShell, запущенный от имени администратора
- Файл `config\memory_ranges.json` (для пункта меню 1)
