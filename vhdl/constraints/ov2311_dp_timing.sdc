# -----------------------------------------------------------------------------
# ov2311_dp_timing.sdc : Libero zamanlama kisitlari (Constraint Manager > Timing)
#
# 1) Once Constraint Manager'da "Derive Constraints" calistir: Libero PF_CCC,
#    PF_IOD_GENERIC_RX ve PF_XCVR_ERM saatlerini kendisi tanimlar.
# 2) Bu dosyayi ekle. Asagidaki saat adlarindaki ornek yollari, Derive
#    Constraints'in yazdigi dosyadaki (veya SmartTime saat listesindeki) gercek
#    adlarla degistir. Ornekler SmartDesign'da varsayilan ornek adlari
#    (PF_CCC_C0_0, PF_IOD_GENERIC_RX_C0_0, PF_XCVR_ERM_C0_0) icindir.
#
# Neden: tasarimda saat alanlari arasi her gecis senkronlayici ya da gray kodlu
# FIFO ile yapildi. pix_clk (27 MHz) PF_CCC'de clk_50'den uretildigi icin
# SmartTime iki saati "iliskili" sayar ve aralarindaki yollari tek saat
# cevriminde bitmesi gereken yol gibi zamanlar; bu da sahte hatalar verir.
# -----------------------------------------------------------------------------

# kart osilatoru (clk_50 pini, 50 MHz)
create_clock -name {clk_50} -period 20 [get_ports {clk_50}]

# her saat alani kendi grubunda, gruplar arasi zamanlama yok
set_clock_groups -asynchronous \
    -group [get_clocks {clk_50}] \
    -group [get_clocks {PF_CCC_C0_0/PF_CCC_C0_0/pll_inst_0/OUT0}] \
    -group [get_clocks {PF_CCC_C0_0/PF_CCC_C0_0/pll_inst_0/OUT1}] \
    -group [get_clocks {PF_IOD_GENERIC_RX_C0_0/PF_IOD_GENERIC_RX_C0_0/CLK_DIV/RX_CLK_G}] \
    -group [get_clocks {PF_XCVR_ERM_C0_0/I_XCVR/LANE0/TX_CLK_R}]
#   OUT0 = pix_clk 27 MHz, OUT1 = CAM_XCLK 24 MHz (CCC'deki siraya gore duzelt)
#   RX_CLK_G = MIPI tarafi saati (rx_clk), LANE0/TX_CLK_R = dpclk 67.5 MHz
