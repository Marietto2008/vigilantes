# cattura-gpu.sh: dalla versione 1 alla versione 2

La versione 1 (`host/cattura-gpu-v1.sh`, sha256 `a79bc67bd639158fb1fa76ad1c98c7742dfa7f0ad5044492156009e2a3790dd6`)
è quella consegnata dal proprietario, conservata senza modifiche. La versione 2 è `host/cattura-gpu.sh`.
Le richieste vengono dalla brief di Vigilantes, §4.1 (v5).

## 1. Lucchetto

`host` e `vm` si rilanciano sotto `lockf -k -t ${CATTURA_GPU_ATTESA:-60} /var/run/cattura-gpu.lock`, così le
chiamate del gestore di Vigilantes, del proprietario e di `ghibli_freebsd.sh --prendi-scheda` non si sovrappongono.
Se l'attesa scade, `lockf` rende 75 e lo script lo traduce nel codice 2 ("occupata"). `stato` e `--prova` non
prendono il lucchetto: non cambiano niente.

## 2. Codici di uscita distinti

| Codice | Significato | Dove |
|---|---|---|
| 0 | fatto, o niente da fare | |
| 1 | errore | tutto il resto |
| 2 | occupata | qemu che nomina la scheda; `devctl` «Device busy» (scheda assegnata a una VM); processi dell'host sulla scheda; dispositivi USB collegati; lucchetto non ottenuto |
| 3 | il kernel in uso non accetta `nvidia.ko` | il controllo di `MODULE_KERNEL_MAXVER` prima di `kldload`, e `kldload` rifiutato |
| 64 | uso sbagliato | aiuto, modo sconosciuto, opzione sconosciuta, `-d` senza selettore |

La v1 usciva con 1 in tutti i casi, aiuto compreso.

## 3. Processi che tengono la scheda attraverso un altro devfs

`processi_host()` unisce a `fuser` l'elenco di `procstat -af`, filtrato sui dispositivi a caratteri (colonna 5
`c`) il cui percorso ricostruito dal kernel finisce con `/nvidia<N>`, `/nvidiactl` o `/nvidia-modeset`.
`fuser` confronta dispositivo e inode del file: un processo che ha aperto la scheda dal devfs montato in un chroot
o in una jail (per esempio `noble`) ha un altro `st_dev` e può sfuggirgli. **Da verificare sull'hardware** (G0.5):
con la scheda all'host e un processo dentro `noble` che apre `/dev/nvidia*`, `fuser` lo vede o no, e
`procstat -af` lo vede. Un percorso che il kernel non sa ricostruire (`-` in colonna 10) resta invisibile a
entrambi.

## 4. Difetto corretto: `stato` si fermava su questo host

Riga `pd=$(kenv -q pptdevs …; kenv -q pptdevs2 …; kenv -q pptdevs3 …)`: `kenv -q` rende 255 per una variabile
che non esiste, la sostituzione prende il codice dell'ultimo comando e con `set -e` lo script usciva subito dopo
l'elenco delle funzioni (rc=255), senza dire niente. Su questo host `pptdevs2` e `pptdevs3` non ci sono: la v1
in `stato` non arrivava mai alle righe su VM, driver, modulo e librerie. Misurato il 28/11/2026 (v1 e v2 prima
della correzione: rc=255; v2 corretta: rc=0). Ogni `kenv` ora ha `|| true`.

## 5. Avviso in `host --prova` senza root

Senza root `pkg which` non legge il database dei pacchetti, quindi la versione per cui è compilato `nvidia.ko` è
sconosciuta e il controllo del kernel salta: `--prova` da utente annunciava un `kldload` che da root viene
fermato (codice 3). Ora lo dice.

## Prove (28/11/2026, sul sistema vero, solo modi che non cambiano niente)

| Comando | Utente | Root |
|---|---|---|
| `stato` | rc=0, tutte le sezioni | rc=0, più «il kernel lo rifiuterà: compilato per FreeBSD 1600031 … il kernel in uso è 1600028» |
| `host --prova` | avviso, poi i due comandi `[prova]`, rc=0 | rc=3, scheda non toccata |
| `vm --prova` | «già tutta a ppt», rc=0 | |
| senza argomenti / `--boh` | rc=64 | |

## Simulazione (`tests/cattura-gpu-sim.sh`, 28/11/2026)

Comandi di sistema finti in testa al `PATH`, stato della scheda in una cartella temporanea, file di stato e
lucchetto spostati lì (`CATTURA_GPU_STATO`, `CATTURA_GPU_LUCCHETTO`, che servono solo a questo). Gira da utente.

- **v2: 15/15** — uso (64), `stato` con `kenv` che rende 255, kmod compilato per una versione successiva (3),
  `kldload` rifiutato (3), qemu che nomina la scheda (2), `devctl` «Device busy» (2), scheda libera, già
  dell'host, `fuser` che vede un processo (2), **solo `procstat` che lo vede da `/…/noble/dev/nvidia0` (2)**,
  `procstat` con un dispositivo che non è nostro (0), lucchetto preso da un'altra chiamata con attesa di 1 s (2),
  lucchetto di nuovo libero (0, e il modulo caricato da `host` viene tolto da `vm`).
- **Controprova, lo stesso simulatore contro la v1: 1/15**. Falliscono proprio i punti cambiati: codici di uscita,
  `stato` (255), il lucchetto, e il caso `noble`, dove la v1 rende 0 e rimetterebbe a ppt una scheda ancora
  aperta da un processo.

Resta da verificare sull'hardware il punto 3 (G0.5): se il `fuser` vero vede o no un processo dentro `noble`.
