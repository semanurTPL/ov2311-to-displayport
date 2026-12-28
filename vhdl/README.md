# OV2311 -> PolarFire MPF100T -> DisplayPort (test tasarimi, VHDL-2008)

Amac: kamera ve goruntu yolunu test etmek. UART'tan `test_en` = 1 yapinca
once iki SN65DPHY440 retimer (ve DS100BR111 redriver), sonra OV2311 ayarlanir, MIPI'den gelen RAW10 goruntu 1280x1024'e kirpilir ve
DisplayPort'tan 1280x1024 @ 60 Hz olarak cikar. Paket (package) kullanilmaz.

Adim adim kurulum, tum baglantilar ve semalar: "OV2311 -> DisplayPort kurulum
kilavuzu" dokumani.

## Ozet
- Giris saati: kartin 50 MHz osilatoru (`clk_50`). PF_CCC: 27 MHz `pix_clk`, 24 MHz kamera XCLK.
- Kamera: OV2311, 2 hat, 800 Mbps/hat (RX_CLK_G 100 MHz), 1600x1300 RAW10, VTS 1476.
- Kirpma: 1600x1300 -> 1280x1024 (ortadan). Ekran: VESA 1280x1024@60 (108 MHz, 4 piksel/saat = 27 MHz).
- DDR yok: 131072 x 33 bit satir FIFO'su (LSRAM), ekran kameraya her karede 0-1 bos satirla kilitlenir.
- DisplayPort: Microchip DP Tx IP, 2 hat x 2.7 Gbps. Kartta AUX/HPD yok: `dp_noaux_ctrl` sabit sira
  (TPS1 -> TPS2 -> MSA -> video) ile "kor" yayin yapar. Monitor bunu kabul etmeyebilir (kilavuz bolum 8).
- Kart: DISP0_OUT_H/L, DISP1_OUT_H/L -> DS100BR111 redriver -> koruma -> DP konnektor.

## DisplayPort TX IP surumu (2.1.0)

display_out, Libero Catalog'daki DisplayPort Tx 2.1.0'a gore yazildi. Kaynak: Libero'nun urettigi
dp_transmitter_C0.v (port listesi) ve DisplayPort_tb.v + tc_videostream.txt (testbench).
Dogrulananlar:
- Port adlari, sirasi ve genislikleri (component kucuk harfle, Verilog'daki gibi).
- `hsync_i`, `vsync_i`, `pixel_val_i` (1 bit): 1'de aktif, testbench'te ters cevrilmeden bagli.
  hsync her satirda bir darbe, vsync karede bir kisa darbe, pixel_val gecerli 4 piksel boyunca 1.
- Ilk piksel pixel_data_i'nin en ust bitlerinde (95..72).
- PADDR bayt adresi: testbench tc_videostream.txt'teki register numarasini x 4 yazar.
  Register'lar: 0x00 video, 0x04, 0x08 hat sayisi, 0x0C, 0x10 scrambler, 0x14 inter-lane skew,
  MSA 0xC0 Mvid, 0xC4 Nvid, 0xC8 HTotal, 0xCC VTotal, 0xD0 HStart, 0xD4 VStart, 0xD8 HSW, 0xDC VSW,
  0xE0 MISC0, 0xE4 MISC1, 0xE8 HWidth, 0xEC VHeight.

DOGRULANMADI (2.1.0 kilavuzu bekleniyor):
- 0x0C: testbench 4 hatla 0xF yaziyor; 2 hat icin dogru deger bilinmiyor (kod 0xF yaziyor).
- 0x04: testbench 0 yaziyor, anlami belgesiz (kod 0 yaziyor).
- 0x18 training_pattern_mode (kor TPS1/TPS2): yalniz 2.2.0 kilavuzunda var, 2.1.0 testbench'i yazmiyor.
- DP hat sirasi: testbench hat cikislarini kullanmiyor. 2.2.0 kilavuzu hat L = [32L+31:32L] diyor,
  Microchip DP referans tasariminda hat 0 en ust dilimde. `LANE_SWAP` generic'i (ov2311_dp_top)
  iki dilimi yer degistirir: false = kilavuz (varsayilan), true = DISP0 ve DISP1 verisi yer degistirir.

## Dosyalar (rtl/ - hepsi Libero'ya eklenir)
| Dosya | Gorev |
|---|---|
| ov2311_dp_top.vhd | EN UST BLOK: ov2311_mipi_top + display_out |
| ov2311_mipi_top.vhd | test_en, sensor ayari, MIPI alici, kirpma, FIFO, zamanlama, LED, sayaclar |
| i2c_reg_init.vhd | kucuk I2C ayar blogu (islem listesi generic ile). 3 kez kullanilir: iki SN65DPHY440 retimer (0x6C: RSTN birak, ID "DPHY100" oku, 4 register yaz; sensorden once) ve DS100BR111 (0x5B: ID 0x67 oku, 7 register yaz) |
| sccb_init.vhd, ov2311_init_rom.vhd | XSHUTDOWN, chip ID 0x2311, 158 register (RPi Linux surucusuyle birebir) |
| csi2_rx_top.vhd | MIPI zinciri: lp_detector, byte_aligner, lane_merger, packet_decoder, ecc, raw10_unpacker, video_cropper, async_fifo, video_out_4ppc |
| mipi_train_rst.vhd | MIPI_TRAINING_LITE RESET_N_I = CLK_TRAIN_DONE AND rst_n (RX_CLK_G ile senkron). Kamera tarafi tek basina (ov2311_mipi_top) kullanilirken top'a konur |
| pll_pd_sync.vhd | PF_CCC PLL_POWERDOWN_N_0 = DEVICE_INIT_DONE, 50 MHz REF_CLK_0 saatiyle senkron birakilmis (Microchip "User Reset Generation Schemes"; CORERESET_PF yerine) |
| display_out.vhd | dp_transmitter_C0 (Libero IP) + dp_noaux_ctrl + dp_mvid_meter |
| video_out_2ppc.vhd | yedek (2 piksel/saat), kullanilmiyor |

tb/ yalniz benzetim icin; Libero'ya EKLEME (dp_transmitter_C0_stub.vhd gercek IP ile ayni adi tasir).

## Ust blok portlari (ov2311_dp_top)
| Port | Baglanti |
|---|---|
| clk_50 | 50 MHz pin (ayni pin PF_CCC REF_CLK_0) |
| pix_clk / pll_lock | PF_CCC OUT0_FABCLK_0 (27 MHz) / PLL_LOCK_0 |
| (PF_CCC PLL_POWERDOWN_N_0) | top portu degil: pll_pd_sync.pll_powerdown_n'e baglanir (pll_pd_sync clk <- clk_50, device_init_done <- PF_INIT_MONITOR DEVICE_INIT_DONE) |
| rst_n | reset butonu (aktif dusuk) |
| test_en | senin UART blogun (1 = baslat, her 0->1 bastan baslatir) |
| rx_clk, l0_rxd, l1_rxd | PF_IOD_GENERIC_RX RX_CLK_G, L0_RXD_DATA, L1_RXD_DATA |
| l0_lp_n, l1_lp_n | PF_IOD_GENERIC_RX L0_LP_DATA_N, L1_LP_DATA_N |
| train_done0/1 | MIPI_TRAINING_LITE (hat 0/1) TRAINING_DONE_O |
| train_rst_n | cikis: CLK_TRAIN_DONE ile AND -> iki MIPI_TRAINING_LITE RESET_N_I; rst_n, RX_CLK_G ile senkron birakilmis |
| xcvr_init_done, tx_pll_lock | giris: PF_INIT_MONITOR XCVR_INIT_DONE ve PF_TX_PLL PLL_LOCK |
| xcvr_rst_n | cikis: PF_XCVR_ERM LANE0/1 PMA_ARST_N ve PCS_ARST_N; TX PLL kilitlenene kadar 0 (referans saat gec gelirse bekler). Referans saat cipinin ayari bu tasarimin disinda |

| cam_rst_n, cam_scl, cam_sda | kamera XSHUTDOWN, SCL, SDA pinleri |
| rt1_rst_n | retimer 1 RSTN (acik-drenaj, 1.8 V); I2C'si cam_scl/cam_sda ile ortak |
| rt2_rst_n, rt2_scl, rt2_sda | retimer 2 RSTN (acik-drenaj), kendi SCL/SDA hatti (1.8 V) |
| eq_scl, eq_sda | DS100BR111 SCL/SDA (bank 4, 3.3 V; ov2311_dp_top'ta) |
| dpclk | PF_XCVR_ERM LANE0_TX_CLK_R (67.5 MHz) |
| xcvr_ready | LANE0_TX_CLK_STABLE AND LANE1_TX_CLK_STABLE |
| dp_lane_data[31:0] / dp_lane_k[3:0] | pcs_encoder_0 TX_DATA / TX_K_CHAR -> XCVR hat 0 -> DISP0 |
| dp_lane_data[63:32] / dp_lane_k[7:4] | pcs_encoder_1 -> XCVR hat 1 -> DISP1 |
| dp_rst_n | iki pcs_encoder RESET_N ve EPCS_TxRSTn |
| led_* | LED pinleri |
| stat_* | UART'a durum: chip_id, frames, crc_err, ecc_err, ecc_fix, sync_err, underflow, rt1, rt2, eq, flags |

Generic: BIT_REVERSE (IOD bit sirasi ters ise true), TEST_PATTERN (sensorun kendi deseni),
CLK_HZ (50000000), SCCB_HZ (100000), SIM_DIV (1, dokunma), RETIMER_EN (true), RT_RXEQ/RT_LPHS/RT_HSDB/RT_HSTX (retimer
register'lari), REDRIVER_EN (true), EQ_ADDR (0x5B), EQ_BOOST (0x01), EQ_DEM (010 = -3.5 dB),
EQ_VOD (011 = 1000 mVpp).

## IP scriptleri
ip/PF_IOD_GENERIC_RX_C0.tcl ve ip/MIPI_TRAINING_LITE_C0.tcl: Libero'da Project > Execute Script
ile calistirilinca IP bilesenlerini dogru ayarlarla olusturur.

## Zamanlama kisitlari
constraints/ov2311_dp_timing.sdc: clk_50 tanimi + saat alanlarini asenkron gruplara
ayirir. Libero'da Derive Constraints'ten sonra ekle, saat adlarini gercek adlarla degistir.
Kod VHDL-2008 ve VHDL-93 ile derlenir; GHDL sentezinden hatasiz gecer.

## Testler (GHDL)
    sh run_tests.sh          # hizli (~1 dk)
    sh run_tests.sh full     # + tam boyut 1600x1300 -> 1280x1024@60 (~5 dk)
    sh run_tests.sh system   # + tum sistem: test_en, SCCB, MIPI, DP dizisi, test_en 0/1 (~8 dk)
    sh run_tests.sh all      # hepsi (+ DS100BR111 cevap vermezken sistem testi)

## Kartta dogrulanacaklar (kisa)
1. AUX'suz yayini monitorun kabul edip etmedigi.
2. DP IP'nin kilavuzda yazmayan birkac register'i (dp_noaux_ctrl SEQ tablosu, [TAHMIN] isaretli):
   Libero'nun IP icin verdigi tc_videostream.txt ile karsilastir.
3. DISP0 = DP hat 0, _H = P; XCVR referans saati; DS100BR111 ayarlari.
4. MIPI pinleri ayni bankta, saat CLKIN pininde, bank 2.5 V.
5. stat_sync_err artiyorsa BIT_REVERSE = true.

AUX'lu (link egitimli) denetleyici: ../ekstra_aux_ile_link_egitimi/ (bu kartta kullanilmiyor).
