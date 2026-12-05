#!/bin/sh
# cattura-gpu.sh, versione 2 - prende la scheda video NVIDIA solo quando non la usa nessuno, ne' un
# processo dell'host ne' una VM, e la da' all'host (driver nvidia) oppure la rimette a ppt per le VM.
# Cambiamenti rispetto alla versione 1: docs/cattura-gpu-v2-changelog.md.
#
# Uso:
#   sh cattura-gpu.sh stato [-d pciD:B:S:F]
#   sh cattura-gpu.sh host  [-d pciD:B:S:F] [--prova]
#   sh cattura-gpu.sh vm    [-d pciD:B:S:F] [--prova]
#
#   stato    chi usa la scheda adesso, driver, versioni; non cambia niente
#   host     la passa al driver nvidia dell'host: carica nvidia.ko se manca, sgancia la funzione video
#            da ppt e controlla che nvidia si agganci
#   vm       la rimette a ppt per una VM, con tutte le sue funzioni (video, audio, USB); toglie
#            nvidia.ko solo se l'aveva caricato "host"
#   -d       la scheda; da solo: l'unica scheda video NVIDIA del sistema
#   --prova  stampa quello che farebbe, senza toccare niente
#
# Libera vuol dire:
#   - nessuna VM la ha. Il controllo che conta lo fa il kernel: ppt rifiuta di staccarsi da una scheda
#     assegnata a una VM (EBUSY), e allora lo script si ferma senza cambiare niente. Prima guarda anche
#     i processi qemu che la nominano; bhyve no, perche' sostituisce i propri argomenti con il nome
#     della VM (setproctitle) e da fuori non si vede quali dispositivi usa;
#   - nessun processo dell'host ha aperto /dev/nvidia*, e alle funzioni USB della scheda non e'
#     collegato niente. I processi si cercano con fuser e anche con procstat -af: fuser confronta
#     dispositivo e inode, e chi ha aperto la scheda dal devfs montato in un chroot o in una jail
#     (per esempio noble) puo' sfuggirgli.
# Se il kernel rifiuta nvidia.ko, lo script si ferma prima di toccare la scheda e dice perche'.
# Quello che "host" cambia viene annotato in /var/run/cattura-gpu.stato; "vm" lo usa per rimettere
# tutto com'era. Serve root (se manca, lo script si rilancia con doas o sudo).
# "host" e "vm" non si sovrappongono: un lucchetto (lockf -k su /var/run/cattura-gpu.lock) li mette
# in fila; chi aspetta piu' di CATTURA_GPU_ATTESA secondi (60) rinuncia con il codice 2.
#
# Codici di uscita:
#   0   fatto (o niente da fare)
#   1   errore
#   2   occupata: una VM, un processo, un dispositivo USB, o il lucchetto preso da un'altra chiamata
#   3   il kernel in uso non accetta nvidia.ko
#   64  uso sbagliato (anche l'aiuto)
set -eu

STATO_FILE="${CATTURA_GPU_STATO:-/var/run/cattura-gpu.stato}"
LUCCHETTO="${CATTURA_GPU_LUCCHETTO:-/var/run/cattura-gpu.lock}"   # tutti e due cambiano solo per le prove
LIBDIR="${NVIDIA_LIB64_DIR:-/compat/linux/usr/lib64}"

esci() {   # esci <codice> <messaggio>
    c=$1
    shift
    echo "ERRORE: $*" >&2
    exit "$c"
}

errore() {
    esci 1 "$@"
}

occupata() {
    esci 2 "$@"
}

aiuto() {
    sed -n '2,/^set -eu/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
    exit 64
}

[ "$(uname -s)" = FreeBSD ] || errore "questo script e' per FreeBSD"

MODO="${1:-}"
case "$MODO" in
    stato | host | vm) shift ;;
    *) aiuto ;;
esac
SEL=""
PROVA=0
while [ $# -gt 0 ]; do
    case "$1" in
        -d)
            [ $# -ge 2 ] || esci 64 "-d vuole un selettore come pci0:4:0:0"
            SEL="$2"
            shift 2
            ;;
        --prova)
            PROVA=1
            shift
            ;;
        *) esci 64 "opzione sconosciuta: $1 (l'elenco esce lanciando lo script senza argomenti)" ;;
    esac
done

if [ "$MODO" != stato ] && [ "$PROVA" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    set -- "$MODO"
    [ -n "$SEL" ] && set -- "$@" -d "$SEL"
    if command -v doas >/dev/null 2>&1; then
        exec doas /bin/sh "$0" "$@"
    elif command -v sudo >/dev/null 2>&1; then
        exec sudo /bin/sh "$0" "$@"
    fi
    errore "servono i permessi di root (doas o sudo)"
fi

# "host" e "vm" passano dal lucchetto: lo script si rilancia sotto lockf. lockf rende 75
# (EX_TEMPFAIL) se l'attesa scade; lo script non rende mai 75, quindi la traduzione in 2 e' sicura.
if [ "$MODO" != stato ] && [ "$PROVA" -eq 0 ] && [ -z "${CATTURA_GPU_DENTRO:-}" ]; then
    set -- "$MODO"
    [ -n "$SEL" ] && set -- "$@" -d "$SEL"
    rc=0
    CATTURA_GPU_DENTRO=1 lockf -k -t "${CATTURA_GPU_ATTESA:-60}" "$LUCCHETTO" /bin/sh "$0" "$@" || rc=$?
    [ "$rc" -eq 75 ] && occupata "un'altra chiamata di cattura-gpu.sh tiene il lucchetto $LUCCHETTO"
    exit "$rc"
fi

# ------------------------------------------------------------------ dispositivi PCI
# righe: nome selettore classe vendor (da pciconf -l)
dispositivi() {
    pciconf -l 2>/dev/null | awk '{
        n = split($1, a, "@"); if (n < 2) next
        sel = a[2]; sub(/:$/, "", sel)
        cl = ""; ve = ""
        for (i = 2; i <= NF; i++) {
            if ($i ~ /^class=/) cl = substr($i, 7)
            if ($i ~ /^vendor=/) ve = substr($i, 8)
        }
        print a[1], sel, cl, ve
    }'
}

driver_di() {   # nome newbus della funzione $1 (ppt0, vgapci1, hdac2, none3, ...)
    dispositivi | awk -v s="$1" '$2 == s { print $1; exit }'
}

nome_scheda() {   # descrizione da pciconf -lv
    pciconf -lv 2>/dev/null | awk -v s="@$1:" '
        index($0, s) { dentro = 1; next }
        dentro && /^[^ \t]/ { exit }
        dentro && /device *=/ { sub(/.*device *= */, ""); gsub(/\047/, ""); print; exit }'
}

# la scheda: unica funzione video NVIDIA (vendor 0x10de, classe 0x03xxxx) o quella data con -d
GPU=$(dispositivi | awk '$4 == "0x10de" && $3 ~ /^0x03/ { print $2 }')
if [ -z "$SEL" ]; then
    [ -n "$GPU" ] || errore "pciconf -l non mostra nessuna scheda video NVIDIA"
    [ "$(printf '%s\n' "$GPU" | wc -l | tr -d ' ')" -eq 1 ] ||
        errore "ci sono piu' schede video NVIDIA: scegline una con -d ($(printf '%s ' $GPU))"
    SEL="$GPU"
else
    printf '%s\n' "$GPU" | grep -qx "$SEL" || errore "$SEL non e' una scheda video NVIDIA (pciconf -l)"
fi
BASE="${SEL%:*}"
FUNZIONI=$(dispositivi | awk -v b="$BASE:" 'index($2, b) == 1 { print $2 }')

# unita' nvidia agganciata alla funzione video ($SEL): nvidia e' figlio di vgapci
unita_nvidia() {
    v=$(driver_di "$SEL")
    case "$v" in vgapci*) ;; *) return 1 ;; esac
    for u in $(sysctl -N dev.nvidia 2>/dev/null | sed -n 's/^dev\.nvidia\.\([0-9][0-9]*\)\.%parent$/\1/p'); do
        if [ "$(sysctl -n "dev.nvidia.$u.%parent" 2>/dev/null)" = "$v" ]; then
            echo "$u"
            return 0
        fi
    done
    return 1
}

# ------------------------------------------------------------------ chi la usa
# processi dell'host con /dev/nvidia<u> o /dev/nvidiactl aperti: "pid nome" per riga
processi_host() {
    u=$(unita_nvidia) || return 0
    f="/dev/nvidia$u"
    [ -e /dev/nvidiactl ] && f="$f /dev/nvidiactl"
    [ -e /dev/nvidia-modeset ] && f="$f /dev/nvidia-modeset"
    # fuser confronta dispositivo e inode del file: chi ha aperto la scheda dal devfs montato in un
    # chroot o in una jail (altro mount, altro st_dev) puo' sfuggirgli. procstat -af elenca i file
    # aperti con il percorso ricostruito dal kernel (colonna 5 "c" = dispositivo a caratteri, colonna
    # 10 il nome): si prendono quelli che finiscono con il nome del dispositivo, su qualunque mount.
    # Un percorso che il kernel non sa ricostruire ("-") resta invisibile a tutti e due.
    # shellcheck disable=SC2086
    p=$({
        fuser $f 2>/dev/null | tr -s ' \t' '\n'
        procstat -af 2>/dev/null | awk -v u="$u" '
            $5 == "c" && ($10 ~ ("/nvidia" u "$") || $10 ~ /\/nvidiactl$/ || $10 ~ /\/nvidia-modeset$/) { print $1 }'
    } | sed '/^$/d' | sort -u | tr '\n' ',' | sed 's/,$//')
    [ -n "$p" ] || return 0
    ps -o pid= -o comm= -p "$p" 2>/dev/null
}

# VM che esistono in vmm (/dev/vmm) e processi qemu che nominano una funzione della scheda
vm_accese() {
    ls /dev/vmm 2>/dev/null | tr '\n' ' ' | sed 's/ $//'
}

processi_vm() {
    modelli=""
    for f in $FUNZIONI; do
        r=${f#pci}
        d=${r%%:*}
        bsf=${r#*:}
        b=${bsf%%:*}
        sf=${bsf#*:}
        s=${sf%%:*}
        fn=${sf#*:}
        modelli="$modelli|$b/$s/$fn|pci$bsf|pci$d:$bsf"
        n=$(driver_di "$f")
        case "$n" in ppt*) modelli="$modelli|$n" ;; esac
    done
    modelli=${modelli#|}
    ps -ax -o pid= -o args= 2>/dev/null | awk -v m="$modelli" '
        BEGIN { k = split(m, mm, "|") }
        $2 ~ /(^|\/)(bhyve|qemu-system-[^ ]*)$/ {
            for (i = 1; i <= k; i++) {
                p = mm[i]; gsub(/\./, "\\.", p); gsub(/\//, "\\/", p)
                if ($0 ~ ("(^|[^0-9a-z])" p "([^0-9]|$)")) { print $1, $2; break }
            }
        }'
}

# dispositivi USB collegati a una funzione xhci della scheda (esclusa la radice)
usb_collegati() {
    n=$(driver_di "$1")
    case "$n" in xhci*) ;; *) return 0 ;; esac
    for b in $(sysctl -N dev.usbus 2>/dev/null | sed -n 's/^dev\.usbus\.\([0-9][0-9]*\)\.%parent$/\1/p'); do
        [ "$(sysctl -n "dev.usbus.$b.%parent" 2>/dev/null)" = "$n" ] || continue
        usbconfig list 2>/dev/null | awk -v b="ugen$b." 'index($1, b) == 1 && $1 != (b "1:")'
    done
}

# ------------------------------------------------------------------ driver nvidia
modulo_presente() {
    kldstat -q -m vgapci/nvidia
}

versione_modulo() {
    sysctl -n hw.nvidia.version 2>/dev/null |
        awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+(\.[0-9]+)?$/) { print $i; exit } }'
}

file_modulo() {   # il primo nvidia.ko lungo kern.module_path
    for d in $(sysctl -n kern.module_path 2>/dev/null | tr ';' ' '); do
        if [ -f "$d/nvidia.ko" ]; then
            echo "$d/nvidia.ko"
            return 0
        fi
    done
    return 1
}

# Versione di FreeBSD per cui e' compilato nvidia.ko, dal pacchetto che lo ha installato (i pacchetti
# kmod finiscono con .<__FreeBSD_version>, per esempio nvidia-kmod-620.70.06.1500068).
compilato_per() {
    f=$(file_modulo) || return 1
    p=$(pkg which -q "$f" 2>/dev/null) || return 1
    v=${p%%_*}
    v=${v%%,*}
    v=${v##*.}
    case "$v" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9]) echo "$v" ;; *) return 1 ;; esac
}

# Ogni kld vale da __FreeBSD_version di compilazione fino alla fine di quel ramo (sys/sys/module.h,
# MODULE_KERNEL_MAXVER). Stampa il motivo se il kernel in uso e' fuori.
incompatibile() {
    c=$(compilato_per) || return 1
    k=$(uname -K)
    m=$(((c / 100000 + 1) * 100000 - 1))
    if [ "$k" -lt "$c" ] || [ "$k" -gt "$m" ]; then
        echo "$(file_modulo) viene da $(pkg which -q "$(file_modulo)"), compilato per FreeBSD $c; vale per i kernel da $c a $m, il kernel in uso e' $k"
        return 0
    fi
    return 1
}

messaggi_kernel() {
    dmesg 2>/dev/null | grep -i -E 'nvidia|already present|already loaded from|depends on|version mismatch' |
        tail -n 6 | sed 's/^/    /'
}

librerie_linux() {   # versioni delle librerie Linux del driver (linux-nvidia-libs) presenti
    ls "$LIBDIR"/libnvidia-opencl.so.* 2>/dev/null | sed -n 's/.*libnvidia-opencl\.so\.\([0-9][0-9.]*[0-9]\)$/\1/p' |
        grep -v '^1$' | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# ------------------------------------------------------------------ stato
mostra_stato() {
    echo "Scheda:   $SEL  $(nome_scheda "$SEL")"
    for f in $FUNZIONI; do
        echo "  funzione $f: $(driver_di "$f")"
    done
    # kenv -q rende 255 per una variabile che non c'e': senza "|| true" l'ultimo kenv faceva uscire
    # lo script (set -e) su ogni sistema senza pptdevs3
    pd=$(kenv -q pptdevs 2>/dev/null || true; kenv -q pptdevs2 2>/dev/null || true; kenv -q pptdevs3 2>/dev/null || true)
    [ -n "$pd" ] && echo "  riservata dal loader: pptdevs=\"$(printf '%s' "$pd" | tr '\n' ' ')\""
    echo "VM in vmm: $(vm_accese)"
    echo "  (quali dispositivi abbia una VM bhyve non si vede da fuori: lo dice il kernel quando si prova a staccarla)"
    pv=$(processi_vm)
    if [ -n "$pv" ]; then
        echo "  processi qemu che nominano la scheda:"
        printf '%s\n' "$pv" | sed 's/^/    /'
    fi
    if u=$(unita_nvidia); then
        echo "Host:     nvidia$u agganciato, driver $(versione_modulo)"
        ph=$(processi_host)
        if [ -n "$ph" ]; then
            echo "  processi che la usano:"
            printf '%s\n' "$ph" | sed 's/^/    /'
        else
            echo "  nessun processo la usa"
        fi
    else
        echo "Host:     il driver nvidia non e' agganciato alla scheda"
    fi
    if modulo_presente; then
        echo "Modulo:   nvidia caricato ($(versione_modulo))"
    else
        f=$(file_modulo || true)
        echo "Modulo:   nvidia non caricato; file ${f:-assente}"
        if motivo=$(incompatibile); then
            echo "  il kernel lo rifiutera': $motivo"
        fi
    fi
    echo "Librerie Linux del driver (linux-nvidia-libs): $(librerie_linux)"
    for f in $FUNZIONI; do
        c=$(usb_collegati "$f")
        [ -n "$c" ] && { echo "USB collegati alla funzione $f:"; printf '%s\n' "$c" | sed 's/^/    /'; }
    done
    return 0
}

# ------------------------------------------------------------------ host
ripristina() {   # rimette la funzione video al driver che aveva ($1: ppt, vgapci, none)
    case "$1" in
        ppt) devctl set driver -f "$SEL" ppt >/dev/null 2>&1 || true ;;
        vgapci) ;;
        *) devctl clear driver -f "$SEL" >/dev/null 2>&1 || true ;;
    esac
}

a_host() {
    if u=$(unita_nvidia); then
        echo "La scheda $SEL e' gia' dell'host (nvidia$u)."
        return 0
    fi
    prima=$(driver_di "$SEL")
    prima=${prima%%[0-9]*}
    pv=$(processi_vm)
    [ -z "$pv" ] || occupata "la scheda e' nominata da una VM in esecuzione; non l'ho toccata:
$(printf '%s\n' "$pv" | sed 's/^/    /')"

    id=""
    if ! modulo_presente; then
        if motivo=$(incompatibile); then
            esci 3 "il kernel rifiuterebbe nvidia.ko: $motivo. Va ricostruito con i sorgenti del kernel in uso; la scheda non e' stata toccata"
        fi
        if [ "$PROVA" -eq 1 ] && [ "$(id -u)" -ne 0 ] && ! compilato_per >/dev/null; then
            echo "  (senza root il database dei pacchetti non e' leggibile: la versione per cui e' compilato"
            echo "   nvidia.ko resta sconosciuta e il controllo del kernel non si puo' fare; prova da root)"
        fi
        echo "Carico il modulo nvidia"
        if [ "$PROVA" -eq 1 ]; then
            echo "  [prova] kldload -v nvidia"
        elif msg=$(kldload -v nvidia 2>&1); then
            id=$(printf '%s\n' "$msg" | sed -n 's/.*id=\([0-9][0-9]*\).*/\1/p' | head -n 1)
        else
            esci 3 "il kernel rifiuta nvidia.ko: $msg
  kernel in uso: $(uname -K) ($(uname -r)); file: $(file_modulo || echo assente)
  messaggi del kernel:
$(messaggi_kernel)
  La scheda non e' stata toccata."
        fi
    fi

    if [ "$prima" != vgapci ]; then
        echo "Sgancio $SEL da $prima e la do' a vgapci (il driver nvidia si aggancia sotto)"
        if [ "$PROVA" -eq 1 ]; then
            echo "  [prova] devctl set driver -f $SEL vgapci"
            return 0
        fi
        if ! msg=$(devctl set driver -f "$SEL" vgapci 2>&1); then
            [ -n "$id" ] && kldunload -i "$id" >/dev/null 2>&1
            case "$msg" in
                *[Bb]usy*) occupata "il kernel non stacca $SEL da $prima: e' assegnata a una VM ($msg). Non ho cambiato niente" ;;
                *) errore "devctl non riesce a spostare $SEL: $msg. Non ho cambiato niente" ;;
            esac
        fi
    fi
    if [ "$PROVA" -eq 1 ]; then
        return 0
    fi

    i=0
    while ! u=$(unita_nvidia) && [ "$i" -lt 20 ]; do
        sleep 0.5
        i=$((i + 1))
    done
    if ! u=$(unita_nvidia); then
        ripristina "$prima"
        [ -n "$id" ] && kldunload -i "$id" >/dev/null 2>&1
        errore "il driver nvidia non si e' agganciato a $SEL; l'ho rimessa com'era ($prima).
  messaggi del kernel:
$(messaggi_kernel)"
    fi
    printf 'scheda=%s\nprima=%s\nmodulo=%s\n' "$SEL" "$prima" "$id" >"$STATO_FILE"

    v=$(versione_modulo)
    echo "Fatto: $SEL e' dell'host come nvidia$u (/dev/nvidia$u), driver $v."
    l=$(librerie_linux)
    case " $l " in
        *" $v "*) echo "  linux-nvidia-libs $v presente: nv-sglrun puo' usarla." ;;
        *) echo "  ATTENZIONE: linux-nvidia-libs e' ${l:-assente}, il modulo e' $v: per nv-sglrun le versioni devono coincidere." ;;
    esac
    if command -v nvidia-smi >/dev/null 2>&1; then
        echo "  nvidia-smi -L:"
        nvidia-smi -L 2>&1 | head -n 4 | sed 's/^/    /' || true
    fi
    echo "  Per rimetterla a ppt: sh $0 vm"
}

# ------------------------------------------------------------------ vm
a_vm() {
    da_fare=""
    for f in $FUNZIONI; do
        case "$(driver_di "$f")" in ppt*) ;; *) da_fare="$da_fare $f" ;; esac
    done
    if [ -z "$da_fare" ]; then
        echo "La scheda $SEL e' gia' tutta a ppt."
        [ "$PROVA" -eq 1 ] || rm -f "$STATO_FILE"
        return 0
    fi
    ph=$(processi_host)
    [ -z "$ph" ] || occupata "processi dell'host usano la scheda; la scheda non e' stata toccata:
$(printf '%s\n' "$ph" | sed 's/^/    /')"
    for f in $da_fare; do
        c=$(usb_collegati "$f")
        [ -z "$c" ] || occupata "alla funzione USB $f della scheda e' collegato qualcosa; la scheda non e' stata toccata:
$(printf '%s\n' "$c" | sed 's/^/    /')"
    done

    id=""
    if [ -f "$STATO_FILE" ] && [ "$(sed -n 's/^scheda=//p' "$STATO_FILE")" = "$SEL" ]; then
        id=$(sed -n 's/^modulo=//p' "$STATO_FILE")
    fi
    # se il modulo l'ha caricato "host", toglierlo prima stacca nvidia da vgapci senza resistenze
    if [ -n "$id" ] && [ "$(sysctl -N dev.nvidia 2>/dev/null | grep -c '\.%parent$')" -le 1 ]; then
        echo "Tolgo il modulo nvidia caricato da \"host\""
        if [ "$PROVA" -eq 1 ]; then
            echo "  [prova] kldunload -i $id"
        elif ! kldunload -i "$id" >/dev/null 2>&1; then
            echo "  (kldunload non riuscito: provo a staccare la scheda comunque)"
        fi
    fi
    for f in $da_fare; do
        echo "Rimetto $f ($(driver_di "$f")) a ppt"
        if [ "$PROVA" -eq 1 ]; then
            echo "  [prova] devctl set driver -f $f ppt"
            continue
        fi
        if ! msg=$(devctl set driver -f "$f" ppt 2>&1); then
            errore "devctl non riesce a dare $f a ppt: $msg
  (con il driver nvidia attaccato succede se nvidia-modeset o nvidia-drm tengono la scheda)"
        fi
    done
    [ "$PROVA" -eq 1 ] && return 0
    rm -f "$STATO_FILE"
    echo "Fatto: $SEL e' a ppt, pronta per una VM."
    for f in $FUNZIONI; do
        echo "  $f: $(driver_di "$f")"
    done
}

case "$MODO" in
    stato) mostra_stato ;;
    host) a_host ;;
    vm) a_vm ;;
esac
