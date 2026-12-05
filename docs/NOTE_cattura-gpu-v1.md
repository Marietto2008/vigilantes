# cattura-gpu.sh, versione 1

Prende la scheda video NVIDIA solo quando in quel momento non la usa nessuno, né un processo dell'host né una
VM. Poi la dà all'host (driver nvidia) oppure la rimette a `ppt` per le VM.

```
sh cattura-gpu.sh stato          # chi la usa, driver, versioni; non cambia niente
sh cattura-gpu.sh host           # all'host: nvidia.ko + vgapci, controlla che nvidia si agganci
sh cattura-gpu.sh vm             # di nuovo a ppt, con tutte le funzioni (video, audio, USB, UCSI)
opzioni: -d pciD:B:S:F (da solo: l'unica scheda video NVIDIA), --prova (stampa senza fare)
```

Con `ghibli_freebsd.sh` le due strade si equivalgono:
- `cattura-gpu.sh host`, poi `ghibli_freebsd.sh` **senza** `--prendi-scheda`, poi `cattura-gpu.sh vm`;
- oppure `ghibli_freebsd.sh --prendi-scheda`, che fa tutto da solo.

## 1. Cosa vuol dire "non usata"

| da chi | come lo sa lo script |
|---|---|
| una VM bhyve | Il controllo che conta lo fa il kernel. `ppt_detach()` rende `EBUSY` se la scheda è assegnata a una VM (`sys/amd64/vmm/io/ppt.c`, riga 199), quindi `devctl` fallisce con "Device busy" e lo script si ferma senza cambiare niente. Da fuori non si vede quali dispositivi usa una VM bhyve: bhyve sostituisce i propri argomenti con il nome della VM (`setproctitle`, `bhyverun.c`, riga 1127). `stato` elenca comunque le VM presenti in `/dev/vmm`. |
| una VM qemu | Si guardano gli argomenti dei processi `qemu-system-*` alla ricerca della scheda in una di queste forme: `B/S/F`, `pciB:S:F`, `pciD:B:S:F` o `pptN`. Se la scheda compare, `host` si ferma prima di toccare qualunque cosa. |
| un processo dell'host | `fuser` su `/dev/nvidiaN`, `/dev/nvidiactl` e `/dev/nvidia-modeset`. Se c'è anche un solo processo, `vm` si ferma e lo nomina. |
| il kernel dell'host | Se `nvidia-modeset` o `nvidia-drm` tengono la scheda, `devctl` rifiuta di staccarla e lo script riporta il messaggio. |
| dispositivi USB sulla scheda | Se la funzione xhci della 2080 Ti è sull'host e ha qualcosa collegato oltre alla radice (`usbconfig list`), `vm` si ferma. Staccarla scollegherebbe quel dispositivo senza avviso. |

## 2. Cosa fa

### `host`

1. Se nvidia è già agganciato alla scheda, lo dice ed esce.
2. Se il modulo nvidia manca (il controllo è sul modulo `vgapci/nvidia`, non sul nome del file), prima controlla
   che il kernel lo accetterà:
   - legge la versione per cui è compilato dal pacchetto che ha installato `nvidia.ko`, cioè il numero finale di
     `nvidia-kmod-…`;
   - un kld vale per i kernel da quella versione fino alla fine del suo ramo (`MODULE_KERNEL_MAXVER`,
     `sys/sys/module.h`, riga 140);
   - se il kernel in uso è fuori da quell'intervallo, lo script si ferma e lo spiega senza tentare.

   Se la versione non si ricava, prova `kldload -v nvidia` e se va si segna l'id. Se il kernel rifiuta, riporta
   `uname -K`, il file e i messaggi del kernel. Il "module already loaded or in kernel" che si vedeva il 16/11
   viene da `linker_load_module()`: la dipendenza da `kernel` non combacia, il linker cerca un file che fornisca
   `kernel`, trova quello già caricato e rende `EEXIST` (`kern_linker.c`, righe 2360 e 2447).
3. Sposta la funzione video su vgapci: `devctl set driver -f pciD:B:S:F vgapci`. nvidia si aggancia sotto
   vgapci. Le altre funzioni della scheda restano dove sono.
4. Aspetta fino a 10 secondi che compaia `nvidiaN`. Il legame fra unità e scheda si ricava da
   `dev.nvidia.N.%parent`. Se nvidia non si aggancia, rimette la scheda com'era, toglie il modulo se l'aveva
   caricato lui e riporta i messaggi del kernel.
5. Annota in `/var/run/cattura-gpu.stato` la scheda, il driver di prima e l'id del modulo, se l'ha caricato lui.
   Poi controlla che `linux-nvidia-libs` abbia la stessa versione del modulo, perché a `nv-sglrun` serve, e
   mostra `nvidia-smi -L` se c'è.

### `vm`

1. Se tutte le funzioni sono già su ppt, lo dice ed esce.
2. Controlla i processi dell'host e i dispositivi USB, come nella tabella sopra.
3. Se il file di stato dice che il modulo nvidia l'ha caricato `host`, e nessun'altra scheda nvidia lo usa, lo
   toglie per primo. Togliere il modulo stacca nvidia da vgapci, e il passaggio a ppt non incontra resistenze.
4. Porta ogni funzione della scheda che non è su ppt a ppt (`devctl set driver -f … ppt`). Se una fallisce si
   ferma e dice quale. Poi cancella il file di stato.

## 3. Verifiche

**Sorgenti di FreeBSD main** (68d4c95, 26/11/2026):
- `ppt_detach()` rende `EBUSY` se la scheda è assegnata a una VM;
- bhyve chiama `setproctitle()`;
- `devctl set driver -f` e `clear driver -f` (`devctl.8`);
- `devctl` accetta selettori `pciD:B:S:F` (`pci_lookup()` in `pci.c`);
- `MODULE_KERNEL_MAXVER`;
- il percorso di `EEXIST` nel linker;
- `fuser` scrive i PID su stdout e i nomi su stderr.

**Sul tuo sistema** (16/11): `devctl set driver -f pci0:4:0:0 vgapci` e il ritorno a `ppt` funzionano.

**Simulazione** (dash; `pciconf`, `kldstat`, `kldload`, `kldunload`, `devctl`, `sysctl`, `fuser`, `ps`, `pkg`,
`usbconfig`, `kenv`, `dmesg` finti, modellati sui comportamenti verificati sopra), 17 casi; `sh -n`, `dash -n` e
shellcheck senza avvisi:

| caso | risultato |
|---|---|
| `stato`, scheda su ppt, pacchetto compilato per 15 | mostra funzioni, pptdevs, VM, modulo; "il kernel lo rifiuterà: compilato per 1500068, vale fino a 1599999, kernel 1600030" |
| `host`, stesso caso | si ferma prima di `kldload`, scheda intatta |
| `host`, origine del modulo sconosciuta, kernel che rifiuta | `kldload` fallisce: messaggio, kernel in uso, file e righe di dmesg; scheda intatta |
| `host`, modulo giusto | modulo caricato, scheda su vgapci, `nvidia0`, controllo di `linux-nvidia-libs`, `nvidia-smi -L`, file di stato |
| `vm` dopo `host` | modulo tolto (id 9), scheda su ppt, file di stato cancellato |
| `host` con la scheda assegnata a una VM bhyve | `devctl` "Device busy": modulo tolto, niente cambiato |
| `host` con un qemu che nomina la scheda | si ferma prima di tutto |
| `host` con la scheda già dell'host | lo dice, non fa niente |
| `vm` con blender che usa la scheda | si ferma e nomina il processo |
| `vm` con il modulo caricato da te e nvidia-modeset che la tiene | `devctl` rifiuta: niente cambiato, il tuo modulo non viene toccato |
| `vm` con audio e USB sull'host e un ricevitore USB collegato | si ferma e nomina il dispositivo |
| `vm`, stesso caso senza dispositivi USB | tutte e quattro le funzioni su ppt |
| `host` con il modulo caricato da te | solo `devctl`; alla fine il modulo resta |
| `--prova` su `host` e `vm` | stampa ogni comando, nessun cambiamento |
| opzione sbagliata, nessun argomento | errore chiaro / aiuto |

## 4. Non verificato

- Niente è girato sulla tua macchina.
- Ipotesi su comportamenti che non ho visto:
  - che nvidia rifiuti di staccarsi (`EBUSY`) quando un processo ha `/dev/nvidia*` aperto, o quando
    nvidia-modeset lo tiene. Il tuo "Device busy" del 2023 va in quella direzione;
  - il formato di `pkg which -q` (nome-versione);
  - la presenza di `dev.nvidia.N.%parent` con il driver vero. Fra i sysctl di newbus è standard.
- Se la versione per cui `nvidia.ko` è compilato non si ricava dal pacchetto, lo script ripiega su `kldload` e sui
  messaggi del kernel.
- Finché `/boot/modules/nvidia.ko` non è ricostruito per il kernel in uso, `host` si ferma al controllo del
  modulo e dice perché. Il motivo è lo stesso del 16/11.
