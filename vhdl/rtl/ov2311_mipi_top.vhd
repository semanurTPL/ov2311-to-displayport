-- -----------------------------------------------------------------------------
-- ov2311_mipi_top
-- Kamera tarafinin ust blogu: OV2311 ayari + MIPI CSI-2 alici + 1280x1024 kirpma
-- + satir FIFO'su + 1280x1024@60 video zamanlamasi (4 piksel/saat, 27 MHz).
-- Cikisindaki video, ekran cikis blogu (display_out) tarafindan pinlere surulur.
--
-- Kartta kamera ile FPGA arasinda art arda iki SN65DPHY440 MIPI retimer var:
--   retimer 1: I2C'si kamerayla ortak (cam_scl/cam_sda), adres 0x6C
--   retimer 2: kendi I2C hatti (rt2_scl/rt2_sda), adres 0x6C
-- test_en (UART'tan): 0 -> iki retimer ve sensor resette, ekran siyah
--                     1 -> once iki retimer (ayni anda): RSTN birakilir, ID okunur,
--                          4 register yazilir; ikisi de bitince sensor: chip ID okunur,
--                          158 register yazilir, akis baslar; goruntu ekrana gelir
-- test_en her 0 -> 1 gecisinde ayar bastan yapilir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ov2311_mipi_top is
    generic (
        CLK_HZ       : natural := 50_000_000;   -- clk_50 frekansi
        BIT_REVERSE  : boolean := false;         -- IOD bit sirasi ters ise true
        TEST_PATTERN : boolean := false;         -- true: sensorun kendi test deseni
        SCCB_HZ      : natural := 100_000;       -- SCCB saati (OV2311 400 kHz'e kadar destekler)
        RETIMER_EN   : boolean := true;          -- kartta iki SN65DPHY440 retimer var
        RT_I2C_HZ    : natural := 100_000;       -- retimer en fazla 100 kHz
        -- retimer register degerleri (SN65DPHY440 veri sayfasi), iki retimer icin ayni
        RT_RXEQ      : std_logic_vector(7 downto 0) := x"05";   -- 0x09: saat ve veri girisi EQ 2.5 dB
        RT_LPHS      : std_logic_vector(7 downto 0) := x"00";   -- 0x0A: LP kenar 18 ns, HS saat kenari 200 ps
        RT_HSDB      : std_logic_vector(7 downto 0) := x"00";   -- 0x0B: HS veri kenarlari 200 ps
        RT_HSTX      : std_logic_vector(7 downto 0) := x"10"    -- 0x0E: HS cikis genligi 200 mV, on vurgu 1.5 dB
    );
    port (
        -- saatler / reset
        clk_50      : in    std_logic;   -- kart osilatoru 50 MHz (SCCB ve kontrol)
        pix_clk      : in    std_logic;   -- PF_CCC: 27 MHz (1280x1024@60, 4 piksel/saat)
        pll_lock     : in    std_logic;   -- PF_CCC LOCK
        rst_n        : in    std_logic;   -- kart reset butonu (aktif dusuk)
        test_en      : in    std_logic;   -- UART'tan: 1 = kamerayi ac, goruntuyu ver
        -- MIPI (PF_IOD_GENERIC_RX + MIPI_TRAINING_LITE'den)
        rx_clk       : in    std_logic;   -- RX_CLK_G, 100 MHz
        l0_rxd       : in    std_logic_vector(7 downto 0);
        l1_rxd       : in    std_logic_vector(7 downto 0);
        train_done0  : in    std_logic;
        train_done1  : in    std_logic;
        l0_lp_n, l1_lp_n : in std_logic;   -- IOD LP_DATA_N (hat 0 / hat 1)
        -- kamera kontrol pinleri
        cam_rst_n    : out   std_logic;   -- OV2311 XSHUTDOWN
        cam_scl      : inout std_logic;
        cam_sda      : inout std_logic;
        -- SN65DPHY440 retimer pinleri (RSTN acik-drenaj: '0' ya da 'Z')
        rt1_rst_n    : out   std_logic;   -- retimer 1 RSTN (I2C'si cam_scl/cam_sda)
        rt2_rst_n    : out   std_logic;   -- retimer 2 RSTN
        rt2_scl      : inout std_logic;   -- retimer 2 kendi I2C hatti
        rt2_sda      : inout std_logic;
        -- video cikisi (pix_clk alani) -> display_out
        vid_hsync    : out   std_logic;
        vid_vsync    : out   std_logic;
        vid_de       : out   std_logic;
        vid_pix      : out   std_logic_vector(95 downto 0);   -- 4 piksel x 24 bit (R=G=B), ilk piksel 95..72
        vid_vs_pulse : out   std_logic;                       -- kare basi darbesi (4 saat)
        -- durum
        led_init_done    : out std_logic;   -- sensor ayarlandi
        led_error        : out std_logic;   -- chip ID / ACK hatasi veya FIFO tasmasi
        led_camera       : out std_logic;   -- kareler geliyor (~0.5 s'de bir yanip soner)
        led_display_lock : out std_logic;   -- ekran kameraya kilitli
        -- UART ile okunacak durum bilgileri (yavas degisir; okurken iki kez okuyup ayni ise kullanin)
        stat_chip_id   : out std_logic_vector(15 downto 0);   -- 0x2311 olmali
        stat_frames    : out std_logic_vector(15 downto 0);   -- gelen kare sayisi (FE), ~60/s artar
        stat_crc_err   : out std_logic_vector(15 downto 0);   -- payload CRC hatasi
        stat_ecc_err   : out std_logic_vector(15 downto 0);   -- duzeltilemeyen baslik hatasi
        stat_ecc_fix   : out std_logic_vector(15 downto 0);   -- duzeltilen baslik hatasi
        stat_sync_err  : out std_logic_vector(15 downto 0);   -- D-PHY sync (0xB8) bulunamadi
        stat_underflow : out std_logic_vector(15 downto 0);   -- ekran tarafinda veri yetismedi
        stat_rt1       : out std_logic_vector(15 downto 0);   -- retimer 1: 15..8 DEVICE_REV, 3 id_err, 2 ack_err, 1 busy, 0 done
        stat_rt2       : out std_logic_vector(15 downto 0);   -- retimer 2: ayni bitler
        stat_flags     : out std_logic_vector(7 downto 0)
            -- 0 init_done, 1 init_busy, 2 ack_error, 3 id_error, 4 fifo_overflow,
            -- 5 merger_overflow, 6 display_locked, 7 test_en
    );
end entity;

architecture rtl of ov2311_mipi_top is
    signal arst, rx_arst : std_logic;
    signal rs_sys, rs_pix, rs_rx : std_logic_vector(3 downto 0) := (others => '1');
    signal rst_sys, rst_pix, rst_rx, rst_cam : std_logic;
    signal en_s : std_logic_vector(1 downto 0) := "00";
    signal start_d, started : std_logic := '0';
    signal init_busy, init_done, ack_err, id_err : std_logic;
    signal chip_id : std_logic_vector(15 downto 0);
    signal c_eccc, c_ecce, c_crc, c_fr, c_se, c_rs, c_uf, c_hold : unsigned(15 downto 0);
    signal fovf, movf, olock : std_logic;
    signal v_ep, v_op : std_logic_vector(23 downto 0);
    signal v_val : std_logic_vector(3 downto 0);
    signal lk_s : std_logic_vector(1 downto 0) := "00";
    signal sda_i : std_logic;
    -- SN65DPHY440 islem listesi: ID "DPHY100 " karsilastir (veri sayfasi Tablo 6-6:
    -- "Addresses 0x07 - 0x00 = {0x20,0x30,0x30,0x31,0x59,0x48,0x50,0x44}" -> 0x00 = 0x44 'D' ... 0x07 = 0x20), REV (0x08) oku, 4 register yaz
    constant RT_SEQ : std_logic_vector :=
        x"10044" & x"10150" & x"10248" & x"10359" & x"10431" & x"10530" & x"10630" & x"10720" &
        x"20800" & x"009" & RT_RXEQ & x"00A" & RT_LPHS & x"00B" & RT_HSDB & x"00E" & RT_HSTX & x"F0000";
    signal cam_start : std_logic;
    signal rt1_rst_l, rt1_scl_low, rt1_sda_low, rt1_busy, rt1_done, rt1_ack, rt1_id : std_logic;
    signal rt2_rst_l, rt2_scl_low, rt2_sda_low, rt2_sda_i, rt2_busy, rt2_done, rt2_ack, rt2_id : std_logic;
    signal rt_both_d : std_logic := '0';
    signal rt1_rev, rt2_rev : std_logic_vector(7 downto 0);
    signal s_scl_low, s_sda_low : std_logic;
begin
    -- reset senkronlama (her saat alani icin)
    arst    <= (not pll_lock) or (not rst_n);
    rx_arst <= arst or not (train_done0 and train_done1);
    process(clk_50, arst) begin
        if arst = '1' then rs_sys <= (others => '1'); elsif rising_edge(clk_50) then rs_sys <= rs_sys(2 downto 0) & '0'; end if;
    end process;
    process(pix_clk, arst) begin
        if arst = '1' then rs_pix <= (others => '1'); elsif rising_edge(pix_clk) then rs_pix <= rs_pix(2 downto 0) & '0'; end if;
    end process;
    process(rx_clk, rx_arst) begin
        if rx_arst = '1' then rs_rx <= (others => '1'); elsif rising_edge(rx_clk) then rs_rx <= rs_rx(2 downto 0) & '0'; end if;
    end process;
    rst_sys <= rs_sys(3); rst_pix <= rs_pix(3); rst_rx <= rs_rx(3);

    -- test_en: senkronla; 0 iken sensor blogu resette (XSHUTDOWN = 0), 0->1'de ayar baslar
    process(clk_50) begin
        if rising_edge(clk_50) then en_s <= en_s(0) & test_en; end if;
    end process;
    rst_cam <= rst_sys or not en_s(1);
    process(clk_50) begin
        if rising_edge(clk_50) then
            start_d <= '0';
            if rst_cam = '1' then started <= '0';
            elsif started = '0' then started <= '1'; start_d <= '1'; end if;
        end if;
    end process;

    -- 1) iki SN65DPHY440 retimer ayni anda ayarlanir (I2C 0x6C). Ikisi de bitince sensor ayari baslar.
    --    Bir retimer cevap vermezse yine de done verir (hata stat_rt1/stat_rt2'de gorunur).
    g_rt : if RETIMER_EN generate
        u_rt1 : entity work.i2c_reg_init      -- kamera hattinda (cam_scl/cam_sda)
            generic map (CLK_HZ => CLK_HZ, SCL_HZ => RT_I2C_HZ, DEV_ADDR => "1101100", SEQ => RT_SEQ)
            port map (clk => clk_50, rst => rst_cam, start => start_d, rst_n_out => rt1_rst_l,
                      scl_low => rt1_scl_low, sda_low => rt1_sda_low, sda_in => sda_i,
                      busy => rt1_busy, done => rt1_done, ack_error => rt1_ack, id_error => rt1_id, rd_val => rt1_rev);
        u_rt2 : entity work.i2c_reg_init      -- kendi hattinda (rt2_scl/rt2_sda)
            generic map (CLK_HZ => CLK_HZ, SCL_HZ => RT_I2C_HZ, DEV_ADDR => "1101100", SEQ => RT_SEQ)
            port map (clk => clk_50, rst => rst_cam, start => start_d, rst_n_out => rt2_rst_l,
                      scl_low => rt2_scl_low, sda_low => rt2_sda_low, sda_in => rt2_sda_i,
                      busy => rt2_busy, done => rt2_done, ack_error => rt2_ack, id_error => rt2_id, rd_val => rt2_rev);
        process(clk_50) begin
            if rising_edge(clk_50) then rt_both_d <= rt1_done and rt2_done; end if;
        end process;
        cam_start <= rt1_done and rt2_done and not rt_both_d;   -- ikisi de bitti -> sensor ayarina gec
    end generate;
    g_nort : if not RETIMER_EN generate
        rt1_rst_l <= '0'; rt1_scl_low <= '0'; rt1_sda_low <= '0'; rt1_busy <= '0'; rt1_done <= '0';
        rt1_ack <= '0'; rt1_id <= '0'; rt1_rev <= (others => '0');
        rt2_rst_l <= '0'; rt2_scl_low <= '0'; rt2_sda_low <= '0'; rt2_busy <= '0'; rt2_done <= '0';
        rt2_ack <= '0'; rt2_id <= '0'; rt2_rev <= (others => '0');
        cam_start <= start_d;
    end generate;
    rt1_rst_n <= '0' when rt1_rst_l = '0' else 'Z';   -- veri sayfasi: RSTN acik-drenaj surulmeli
    rt2_rst_n <= '0' when rt2_rst_l = '0' else 'Z';
    rt2_scl   <= '0' when rt2_scl_low = '1' else 'Z';
    rt2_sda   <= '0' when rt2_sda_low = '1' else 'Z';
    rt2_sda_i <= to_x01(rt2_sda);

    -- 2) OV2311 ayari (SCCB). Retimer 1 ile ayni hat, sirayla kullanilir (adresler farkli: 0x6C / 0x60).
    --    Kartta SCL/SDA pull-up'lari olmali.
    cam_scl <= '0' when (s_scl_low or rt1_scl_low) = '1' else 'Z';
    cam_sda <= '0' when (s_sda_low or rt1_sda_low) = '1' else 'Z';
    sda_i   <= to_x01(cam_sda);                      -- pull-up 'H' -> '1' (benzetim icin; sentezde etkisiz)
    u_init : entity work.sccb_init generic map (CLK_HZ => CLK_HZ, SCL_HZ => SCCB_HZ, TEST_PATTERN => TEST_PATTERN)
        port map (clk => clk_50, rst => rst_cam, start => cam_start, sensor_rst_n => cam_rst_n,
                  scl_low => s_scl_low, sda_low => s_sda_low, sda_in => sda_i,
                  busy => init_busy, done => init_done, ack_error => ack_err, id_error => id_err, chip_id => chip_id);

    -- MIPI CSI-2 alici + kirpma + FIFO + video zamanlamasi
    u_rx : entity work.csi2_rx_top
        generic map (BIT_REVERSE => BIT_REVERSE)
        port map (rx_clk => rx_clk, rx_rst => rst_rx, l0_rxd => l0_rxd, l1_rxd => l1_rxd,
                  l0_lp_n => l0_lp_n, l1_lp_n => l1_lp_n,
                  pix_clk => pix_clk, pix_rst => rst_pix,
                  hsync => vid_hsync, vsync => vid_vsync, de => vid_de, even_pix => v_ep, odd_pix => v_op,
                  dp_pixel_data => vid_pix, dp_pixel_val => v_val, dp_vsync => vid_vs_pulse,
                  cnt_ecc_corrected => c_eccc, cnt_ecc_error => c_ecce, cnt_crc_error => c_crc,
                  cnt_frames => c_fr, cnt_sync_error => c_se, fifo_overflow => fovf, merger_overflow => movf,
                  out_locked => olock, cnt_resync => c_rs, cnt_underflow => c_uf, cnt_hold_lines => c_hold);

    -- LED'ler
    led_init_done <= init_done;
    led_error     <= ack_err or id_err or fovf or movf or rt1_ack or rt1_id or rt2_ack or rt2_id;
    led_camera    <= c_fr(4);
    process(clk_50) begin
        if rising_edge(clk_50) then lk_s <= lk_s(0) & olock; end if;
    end process;
    led_display_lock <= lk_s(1);

    stat_chip_id   <= chip_id;
    stat_frames    <= std_logic_vector(c_fr);
    stat_crc_err   <= std_logic_vector(c_crc);
    stat_ecc_err   <= std_logic_vector(c_ecce);
    stat_ecc_fix   <= std_logic_vector(c_eccc);
    stat_sync_err  <= std_logic_vector(c_se);
    stat_underflow <= std_logic_vector(c_uf);
    stat_rt1       <= rt1_rev & "0000" & rt1_id & rt1_ack & rt1_busy & rt1_done;
    stat_rt2       <= rt2_rev & "0000" & rt2_id & rt2_ack & rt2_busy & rt2_done;
    stat_flags     <= en_s(1) & lk_s(1) & movf & fovf & id_err & ack_err & init_busy & init_done;
end architecture;
