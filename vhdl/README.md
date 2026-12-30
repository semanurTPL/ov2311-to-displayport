# OV2311 -> PolarFire MPF100T -> DisplayPort (test tasarimi, VHDL-93 / VHDL-2008)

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

## Kod yapisi (versiyon-7)
Butun bloklar ayni kurallarla yazildi:
- Her blokta akis acik bir durum makinesi (FSM) ile ilerler; durum adlari ne yapildigini soyler
  (STATE_READ_DEVICE_ID, STATE_WRITE_CONFIGURATION ...). Dosya basinda akis sirasi yazilidir.
- Sinyal, port ve generic adlari anlamlidir (2-3 harfli kisaltma yok). Ust bloklarin dis port adlari
  HDL Designer baglantilari bozulmasin diye degistirilmedi.
- Cipe ozgu her sey (register adresleri, degerler, bekleme sureleri) o cipin driver'inin icindedir;
  ust blok yalniz `enable` / `command_configure` verir ve `busy` / `done` / hata bayraklarini okur.
- Paket (package) yok; VHDL-93 ile derlenir.

I2C katmanlari (her I2C hattinda bir master):

    cip driver'i (FSM)  ->  i2c_register_access  ->  i2c_master (proje I2C master'i)  ->  SCL/SDA pinleri
    "0x09'a 0x05 yaz"       register adresi + veri       START, bayt, ACK, STOP,
                            baytlarini hazirlar           zaman asimi, hat kilitli denetimi

| Hat | Cipler | Hiz |
|---|---|---|
| cam_scl / cam_sda | retimer 1 (0x6C), sonra OV2311 (0x60) - sirayla ayni master | 100 kHz (retimer siniri; retimer yoksa SCCB_HZ) |
| rt2_scl / rt2_sda | retimer 2 (0x6C) | 100 kHz |
| eq_scl / eq_sda | DS100BR111 (0x5B) | 100 kHz |

Acilis sirasi (ov2311_mipi_top, BRINGUP_* durumlari): test_en = 0 -> BRINGUP_DISABLED (sensor kapali,
retimer'lar resette) -> test_en = 1 -> CONFIGURE_RETIMERS / WAIT_RETIMERS (iki retimer ayni anda) ->
CONFIGURE_SENSOR / WAIT_SENSOR -> RUNNING. test_en her 0 olunca her sey bastan baslar.
Bir cip cevap vermese de sira durmaz; hata durum bitlerinde kalir.

## Dosyalar (rtl/ - hepsi Libero'ya eklenir)
| Dosya | Gorev |
|---|---|
| ov2311_dp_top.vhd | EN UST BLOK: ov2311_mipi_top + display_out + DS100BR111 ayari |
| ov2311_mipi_top.vhd | test_en, acilis FSM'i, retimer ve sensor ayari, MIPI alici, LED, sayaclar |
| i2c_master.vhd | projenin I2C master'i (degistirilmeden kullanildi) |
| i2c_register_access.vhd | "register yaz / oku" istegini i2c_master komutuna cevirir (8 veya 16 bit register adresi) |
| sn65dphy440_driver.vhd | SN65DPHY440 retimer: RSTN, 1 ms bekle, DEVICE_ID 0x00-0x07 ("DPHY100 "), DEVICE_REV 0x08, 0x09/0x0A/0x0B/0x0E yaz, 0x09 geri oku |
| ov2311_driver.vhd, ov2311_init_rom.vhd | OV2311: XSHUTDOWN, 10 ms bekle, 158 register listesi (RPi Linux surucusuyle birebir), chip ID 0x300A/0x300B = 0x2311 |
| ds100br111_driver.vhd | DS100BR111: 0x51 = 0x67 kontrol, 0x06 = 0x18 (register yazma izni), EQ / de-emphasis / VOD |
| reset_synchronizer.vhd, signal_synchronizer.vhd | saat alanlari arasi reset ve tek bit gecisi |
| csi2_rx_top.vhd | MIPI zinciri: csi2_lp_detector, csi2_byte_aligner, csi2_lane_merger, csi2_packet_decoder, csi2_ecc, raw10_unpacker, video_cropper, async_fifo, video_out_4ppc |
| mipi_train_rst.vhd | MIPI_TRAINING_LITE RESET_N_I = CLK_TRAIN_DONE AND rst_n (RX_CLK_G ile senkron) |
| pll_pd_sync.vhd | PF_CCC PLL_POWERDOWN_N_0 = DEVICE_INIT_DONE, 50 MHz ile senkron |
| display_out.vhd | dp_transmitter_C0 (Libero IP) + dp_noaux_ctrl + dp_mvid_meter |

Kaldirilanlar: i2c_reg_init.vhd, sccb_init.vhd (yerlerine driver'lar), video_out_2ppc.vhd (kullanilmiyordu).

tb/ yalniz benzetim icin; Libero'ya EKLEME (dp_transmitter_C0_stub.vhd gercek IP ile ayni adi tasir).

## Durum bitleri (UART)
| Cikis | Bitler |
|---|---|
| stat_rt1 / stat_rt2 | 15..8 DEVICE_REV, 7 = 0, 6 verify_error (0x09 geri okunan deger yazilanla ayni degil), 5..4 ilk I2C hata kodu, 3 id_error, 2 i2c_error, 1 busy, 0 done |
| stat_eq | 15..8 register 0x51 (0x67 beklenir), 7..6 = 0, 5..4 ilk I2C hata kodu, 3 id_error, 2 i2c_error, 1 busy, 0 done |
| stat_flags | 7 test_en, 6 ekran kilitli, 5 merger_overflow, 4 fifo_overflow, 3 sensor id_error, 2 sensor i2c_error, 1 sensor busy, 0 sensor done |
| stat_chip_id | sensorden okunan 0x300A/0x300B |

I2C hata kodu: 00 hata yok, 01 cevap yok (NACK), 10 zaman asimi (ornegin SCL yukari cikmiyor),
11 hat kilitli (SDA 0'da kaliyor). Basarisiz okuma 0xFF dondurur. Zaman asimi / hat kilitli
gorulunce o cipin listesi birakilir (kalan islemler de basarisiz olacagi icin); sira digerine gecer.
Ornek degerler: 0101 = retimer saglam (REV 0x01 benzetim modeli; kartta REV 0x02 okundu),
FF1D = cip hic cevap vermiyor, stat_eq 6701 = DS100BR111 saglam.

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
CLK_HZ (50000000), SCCB_HZ (100000; yalniz RETIMER_EN = false iken), I2C_TIMEOUT_US (25000), SIM_DIV (1, dokunma), RETIMER_EN (true), RT_RXEQ/RT_LPHS/RT_HSDB/RT_HSTX (retimer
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
    sh run_tests.sh          # TUM testler tek komutla (~45 dk), sonda ozet; bir test gecmezse cikis kodu 1
    sh run_tests.sh quick    # uzun sistem testleri haric (~1.5 dk)

| Test | Ne denetlenir |
|---|---|
| vhdl93 | tum RTL --std=93c ile derlenir, ov2311_dp_top elaborasyonu |
| synth | ghdl --synth: ov2311_mipi_top, dp_noaux_ctrl, dp_mvid_meter, ds100br111_driver, mipi_train_rst, pll_pd_sync |
| ecc_crc, mipi_train_rst, pll_pd_sync | blok testleri |
| bringup_0 | normal acilis; test_en ayarin ortasinda kapatilip acilir, bitince bir kez daha; sensore 158 register listedeki sirayla ve dogru degerle yazilir; MIPI saati yokken takilma olmaz |
| bringup_1 | kamera cevap vermiyor: sensor i2c_error + id_error, chip ID FFFF, retimer'lar etkilenmez |
| bringup_2 | retimer 1 ve kamera cevap vermiyor (kartta gorulen durum): stat_rt1 = FF1D, retimer 2 saglam |
| bringup_3 | kamera hattinda SDA hep 0: hata kodu 10/11, sira takilmadan biter, retimer 2 etkilenmez |
| bringup_4 | kamera hattinda SCL hep 0: ayni |
| bringup_5 | retimer 2 cevap vermiyor: stat_rt2 = FF1D, sensor yine ayarlanir |
| csi2_basic, csi2_dphy | CSI-2 alici: ECC/CRC hatali paketler, LP gecisleri, standart D-PHY sureleri, kirpma, FIFO |
| csi2_full | tam boyut 1600x1300 -> 1280x1024@60 |
| system | tum sistem (ov2311_dp_top): 2 retimer + OV2311 + DS100BR111 ayari, MIPI, DP dizisi, her piksel karsilastirilir, test_en 0/1 |
| system_no_eq | DS100BR111 cevap vermiyor: stat_eq = FF1D, goruntu yolu yine calisir |
| system_swap | LANE_SWAP = true |

Benzetimin GOSTEREMEDIGI (kartta olculmeli): pin atamasi ve I/O standardi, gerilim seviyeleri,
pull-up degerleri ve SCL/SDA kenar sureleri, gercek cipin davranisi (modeller veri sayfasina gore
yazildi), MIPI hatlarinin gercek zamanlamasi / IOD egitimi, transceiver ve monitorun AUX'suz
yayini kabul edip etmedigi, Libero zamanlama analizi.

## Kartta dogrulanacaklar (kisa)
1. AUX'suz yayini monitorun kabul edip etmedigi.
2. DP IP'nin kilavuzda yazmayan birkac register'i (dp_noaux_ctrl SEQ tablosu, [TAHMIN] isaretli):
   Libero'nun IP icin verdigi tc_videostream.txt ile karsilastir.
3. DISP0 = DP hat 0, _H = P; XCVR referans saati; DS100BR111 ayarlari.
4. MIPI pinleri ayni bankta, saat CLKIN pininde, bank 2.5 V.
5. stat_sync_err artiyorsa BIT_REVERSE = true.

AUX'lu (link egitimli) denetleyici: ../ekstra_aux_ile_link_egitimi/ (bu kartta kullanilmiyor).
