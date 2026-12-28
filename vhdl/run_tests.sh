#!/bin/sh
# GHDL (VHDL-2008) ile testler:
#   sh run_tests.sh          hizli testler (~1 dk)
#   sh run_tests.sh full     + tam boyut 1600x1300 -> 1280x1024@60 (~5 dk)
#   sh run_tests.sh system   + tum sistem: test_en, SCCB, MIPI, DP dizisi (~8 dk)
#   sh run_tests.sh all      hepsi (+ DS100BR111 cevap vermezken sistem testi)
set -e
cd "$(dirname "$0")"
W=build; rm -rf $W; mkdir -p $W
G="ghdl -a --std=08 --workdir=$W"
R="ghdl -r --std=08 --workdir=$W"
$G rtl/ov2311_init_rom.vhd rtl/csi2_ecc.vhd rtl/csi2_lp_detector.vhd rtl/csi2_byte_aligner.vhd \
   rtl/csi2_lane_merger.vhd rtl/csi2_packet_decoder.vhd rtl/raw10_unpacker.vhd rtl/video_cropper.vhd \
   rtl/async_fifo.vhd rtl/video_out_2ppc.vhd rtl/video_out_4ppc.vhd rtl/sccb_init.vhd rtl/i2c_reg_init.vhd rtl/csi2_rx_top.vhd \
   rtl/ov2311_mipi_top.vhd rtl/mipi_train_rst.vhd rtl/pll_pd_sync.vhd rtl/dp_mvid_meter.vhd rtl/dp_noaux_ctrl.vhd
$G tb/dp_transmitter_C0_stub.vhd          # DP TX IP'nin benzetim modeli (Libero'da gercek IP gelir)
$G rtl/display_out.vhd rtl/ov2311_dp_top.vhd
$G tb/i2c_dev_model.vhd tb/tb_ecc_crc.vhd tb/tb_sccb.vhd tb/tb_top.vhd tb/tb_system.vhd tb/tb_mipi_train_rst.vhd tb/tb_pll_pd_sync.vhd
ghdl -e --std=08 --workdir=$W ov2311_dp_top && echo "OV2311_DP_TOP: elaborasyon tamam"
$R tb_ecc_crc 2>&1 | grep -o "TB_ECC_CRC.*"
$R tb_sccb    2>&1 | grep -o "TB_SCCB.*"
$R tb_mipi_train_rst 2>&1 | grep -o "TB_MIPI_TRAIN_RST.*"
$R tb_pll_pd_sync 2>&1 | grep -o "TB_PLL_PD_SYNC.*"
echo "== tb_top (4 piksel/saat, DP TX arayuzu)"
$R tb_top --ieee-asserts=disable-at-0 2>&1 | sed -n 's/.*(report note): //p' | sed -n '/SONUC/,/TB_TOP/p'
echo "== tb_top (D-PHY standart sureleri: THS-PREPARE+ZERO 160 ns, LP-HS gecisinde sahte 0xB8)"
$R tb_top --ieee-asserts=disable-at-0 -gNLP00=5 -gNZERO=11 -gBADPREP=true -gSLOT=80 -gFRAME_CLKS=3840 -gH_BP=18 -gPIX_HALF_PS=14286 \
  2>&1 | sed -n 's/.*(report note): //p' | sed -n '/SONUC/,/TB_TOP/p'
echo "== tb_top (2 piksel/saat, even/odd)"
$R tb_top --ieee-asserts=disable-at-0 -gPPC=2 -gH_ACT=40 -gH_FP=4 -gH_SYNC=4 -gH_BP=16 -gIMGX=8 -gPIX_HALF_PS=7500 \
  2>&1 | sed -n 's/.*(report note): //p' | grep "TB_TOP"
if [ "$1" = "full" ] || [ "$1" = "all" ]; then
  echo "== tb_top tam boyut: 1600x1300 -> 1280x1024@60, 4 piksel/saat @ 27 MHz"
  $R tb_top --ieee-asserts=disable-at-0 \
    -gSW=1600 -gSH=1300 -gXOG=40 -gWG=320 -gYO=138 -gCH=1024 \
    -gH_ACT=320 -gH_FP=12 -gH_SYNC=28 -gH_BP=62 -gV_ACT=1024 -gV_FP=1 -gV_SYNC=3 -gV_BP=38 \
    -gIMGX=0 -gIMGY=0 -gSLOT=1130 -gFRAME_CLKS=1666148 -gCAM_EXTRA=1732 -gPIX_HALF_PS=18519 \
    -gNFRAMES=3 -gFIFO_A=17 2>&1 | sed -n 's/.*(report note): //p' | sed -n '/SONUC/,/TB_TOP/p'
fi
if [ "$1" = "system" ] || [ "$1" = "all" ]; then
  echo "== tb_system: test_en -> 2 retimer + OV2311 + DS100BR111 ayari -> MIPI -> kirpma -> DP (AUX'suz) -> test_en 0/1"
  $R tb_system --ieee-asserts=disable-at-0 2>&1 | sed -n 's/.*(report note): //p'
fi
if [ "$1" = "all" ]; then
  echo "== tb_system, DS100BR111 cevap vermiyor (goruntu yolu yine calismali)"
  $R tb_system --ieee-asserts=disable-at-0 -gEQ_ABSENT=true 2>&1 | sed -n 's/.*(report note): //p' | grep -E "HATA|DS100|TB_SYSTEM"
fi
