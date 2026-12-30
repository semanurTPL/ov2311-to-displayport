#!/bin/sh
# -----------------------------------------------------------------------------
# Tum benzetim testleri, tek komut (GHDL, VHDL-2008 benzetim; RTL ayrica VHDL-93 ile denetlenir):
#   sh run_tests.sh          TUM testler (~45 dk)
#   sh run_tests.sh quick    yalniz hizli testler (~1.5 dk, uzun sistem testleri haric)
# Her testin sonucu GECTI / BASARISIZ olarak yazilir; en sonda ozet verilir.
# Herhangi bir test gecmezse betik 1 ile cikar.
# -----------------------------------------------------------------------------
cd "$(dirname "$0")"
MODE=${1:-all}
W=build; rm -rf $W; mkdir -p $W
LOG=$W/log; mkdir -p $LOG
PASS=0; FAIL=0; FAILED=""

RTL="rtl/i2c_master.vhd rtl/reset_synchronizer.vhd rtl/signal_synchronizer.vhd rtl/i2c_register_access.vhd
     rtl/ov2311_init_rom.vhd rtl/sn65dphy440_driver.vhd rtl/ov2311_driver.vhd rtl/ds100br111_driver.vhd
     rtl/csi2_ecc.vhd rtl/csi2_lp_detector.vhd rtl/csi2_byte_aligner.vhd rtl/csi2_lane_merger.vhd
     rtl/csi2_packet_decoder.vhd rtl/raw10_unpacker.vhd rtl/video_cropper.vhd rtl/async_fifo.vhd
     rtl/video_out_4ppc.vhd rtl/csi2_rx_top.vhd rtl/ov2311_mipi_top.vhd rtl/mipi_train_rst.vhd rtl/pll_pd_sync.vhd
     rtl/dp_mvid_meter.vhd rtl/dp_noaux_ctrl.vhd"
STUB="tb/dp_transmitter_C0_stub.vhd"            # DP TX IP'nin benzetim modeli (Libero'da gercek IP gelir)
DPRTL="rtl/display_out.vhd rtl/ov2311_dp_top.vhd"
TB="tb/i2c_dev_model.vhd tb/ov2311_sccb_model.vhd tb/tb_ecc_crc.vhd tb/tb_mipi_train_rst.vhd tb/tb_pll_pd_sync.vhd
    tb/tb_camera_bringup.vhd tb/tb_top.vhd tb/tb_system.vhd"

echo "== 1. VHDL-93 uyumu: tum RTL (--std=93c) analiz + ov2311_dp_top elaborasyonu"
mkdir -p $W/v93
if ghdl -a --std=93c --workdir=$W/v93 $RTL $STUB $DPRTL && ghdl -e --std=93c --workdir=$W/v93 ov2311_dp_top; then
    echo "   GECTI"; PASS=$((PASS + 1))
else
    echo "   BASARISIZ"; FAIL=$((FAIL + 1)); FAILED="$FAILED vhdl93"
fi

echo "== 2. Sentezlenebilirlik: ghdl --synth (ov2311_mipi_top, dp_noaux_ctrl, dp_mvid_meter, ds100br111 yolu)"
SYN_OK=1
for top in ov2311_mipi_top dp_noaux_ctrl dp_mvid_meter ds100br111_driver mipi_train_rst pll_pd_sync; do
    if ghdl --synth --std=93c --workdir=$W/v93 $top > $LOG/synth_$top.txt 2>&1; then :; else SYN_OK=0; echo "   $top: HATA (bkz. $LOG/synth_$top.txt)"; fi
done
if [ $SYN_OK = 1 ]; then echo "   GECTI"; PASS=$((PASS + 1)); else echo "   BASARISIZ"; FAIL=$((FAIL + 1)); FAILED="$FAILED synth"; fi

echo "== 3. Benzetim icin derleme (VHDL-2008)"
ghdl -a --std=08 --workdir=$W $RTL $STUB $DPRTL $TB || { echo "   DERLEME HATASI"; exit 1; }
for t in tb_ecc_crc tb_mipi_train_rst tb_pll_pd_sync tb_camera_bringup tb_top tb_system; do
    ghdl -e --std=08 --workdir=$W $t || { echo "   ELABORASYON HATASI: $t"; exit 1; }
done
echo "   tamam"

# run AD "aciklama" tb [generic'ler...]  -> sonucu GECTI/BASARISIZ satirindan okur
run() {
    name=$1; text=$2; shift 2
    echo "== $name: $text"
    ghdl -r --std=08 --workdir=$W "$@" --ieee-asserts=disable-at-0 > $LOG/$name.txt 2>&1
    sed -n 's/.*(report note): //p' $LOG/$name.txt | grep -E "HATA|UYUMSUZ" | head -20 | sed 's/^/   /'
    if grep -q "GECTI" $LOG/$name.txt && ! grep -q "BASARISIZ" $LOG/$name.txt; then
        echo "   GECTI"; PASS=$((PASS + 1))
    else
        echo "   BASARISIZ (ayrinti: $LOG/$name.txt)"; FAIL=$((FAIL + 1)); FAILED="$FAILED $name"
    fi
}

run ecc_crc        "CSI-2 ECC (tek bit duzeltme, cift bit algilama) ve CRC-16" tb_ecc_crc
run mipi_train_rst "MIPI training reset senkronlayici" tb_mipi_train_rst
run pll_pd_sync    "PLL powerdown senkronlayici" tb_pll_pd_sync

run bringup_0 "acilis: normal + test_en ayar ortasinda ve sonra kapat/ac + MIPI saati yok" tb_camera_bringup -gSCENARIO=0
run bringup_1 "acilis: kamera cevap vermiyor (NACK)"                       tb_camera_bringup -gSCENARIO=1
run bringup_2 "acilis: retimer 1 ve kamera cevap vermiyor (karttaki durum)" tb_camera_bringup -gSCENARIO=2
run bringup_3 "acilis: kamera hattinda SDA hep 0"                          tb_camera_bringup -gSCENARIO=3
run bringup_4 "acilis: kamera hattinda SCL hep 0 (pull-up yok / kisa devre)" tb_camera_bringup -gSCENARIO=4
run bringup_5 "acilis: retimer 2 cevap vermiyor"                           tb_camera_bringup -gSCENARIO=5

run csi2_basic "CSI-2 alici: ECC/CRC hatali paketler, LP gecisleri, kirpma, FIFO, 4 piksel/saat" tb_top
run csi2_dphy  "CSI-2 alici: standart D-PHY sureleri, LP->HS gecisinde sahte 0xB8" \
    tb_top -gNLP00=5 -gNZERO=11 -gBADPREP=true -gSLOT=80 -gFRAME_CLKS=3840 -gH_BP=18 -gPIX_HALF_PS=14286

if [ "$MODE" != "quick" ]; then
    run csi2_full "CSI-2 alici tam boyut: 1600x1300 -> 1280x1024@60, 27 MHz" tb_top \
        -gSW=1600 -gSH=1300 -gXOG=40 -gWG=320 -gYO=138 -gCH=1024 \
        -gH_ACT=320 -gH_FP=12 -gH_SYNC=28 -gH_BP=62 -gV_ACT=1024 -gV_FP=1 -gV_SYNC=3 -gV_BP=38 \
        -gIMGX=0 -gIMGY=0 -gSLOT=1130 -gFRAME_CLKS=1666148 -gCAM_EXTRA=1732 -gPIX_HALF_PS=18519 \
        -gNFRAMES=3 -gFIFO_A=17
    run system        "tum sistem: test_en -> 2 retimer + OV2311 + DS100BR111 -> MIPI -> kirpma -> DP -> test_en 0/1" tb_system
    run system_no_eq  "tum sistem, DS100BR111 cevap vermiyor (goruntu yolu yine calismali)" tb_system -gEQ_ABSENT=true
    run system_swap   "tum sistem, LANE_SWAP = true" tb_system -gLANE_SWAP=true -gNFRAMES=1
fi

echo
echo "=================== OZET: $PASS gecti, $FAIL gecmedi ==================="
[ $FAIL -eq 0 ] || { echo "gecmeyenler:$FAILED"; exit 1; }
