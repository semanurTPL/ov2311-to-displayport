-- -----------------------------------------------------------------------------
-- ov2311_dp_top
-- Kendi yazdigimiz mantigin en ust blogu = ov2311_mipi_top + display_out.
-- HDL Designer'da bu blok Microchip IP'leriyle baglanir (kilavuza bakin):
--   PF_CCC (50 MHz giris)  -> pix_clk 27 MHz, cam_xclk 24 MHz, LOCK
--   PF_IOD_GENERIC_RX + 2 x MIPI_TRAINING_LITE -> rx_clk, l0/l1_rxd, train_done
--   2 x pcs_encoder + PF_XCVR_ERM (+ PF_TX_PLL, PF_XCVR_REF_CLK) -> DISP0 / DISP1
--   + DS100BR111 DP redriver ayari (kendi I2C hatti, SMBus adresi 0x5B, 3.3 V):
--     ds100br111_driver -> i2c_register_access -> i2c_master
-- test_en (UART'tan): 1 -> iki retimer, kamera ve DS100BR111 ayarlanir, DP dizisi
--                     calisir, goruntu cikar.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ov2311_dp_top is
    generic (
        CLK_HZ       : natural := 50_000_000;   -- clk_50 frekansi (kart osilatoru)
        BIT_REVERSE  : boolean := false;    -- IOD bit sirasi ters ise true
        TEST_PATTERN : boolean := false;    -- true: sensorun kendi test deseni (lens/isiktan bagimsiz)
        LANE_SWAP    : boolean := false;    -- DP hat sirasi: false = IP kilavuzu, true = DISP0/DISP1 verisi yer degistirir
        SCCB_HZ      : natural := 100_000;  -- yalniz RETIMER_EN = false iken kullanilir (retimer varken kamera hatti 100 kHz)
        RETIMER_EN   : boolean := true;     -- kartta iki SN65DPHY440 retimer var
        I2C_TIMEOUT_US : natural := 25_000; -- i2c_master: bir durumda en fazla bekleme (SMBus 25 ms)
        -- DS100BR111 (DP redriver, ENSMB = 1: SMBus modu). Kanal A ve B = DP hat 0 ve 1 (ayni ayar)
        REDRIVER_EN  : boolean := true;
        EQ_ADDR      : std_logic_vector(6 downto 0) := "1011011";   -- 0x5B (AD0..AD3 pinleriyle secili)
        EQ_BOOST     : std_logic_vector(7 downto 0) := x"01";       -- 0x0F/0x16 giris EQ (kisa FPGA hatti: 0x00 ya da 0x01)
        EQ_DEM       : std_logic_vector(2 downto 0) := "010";       -- 0x11/0x18 cikis de-emphasis: 010 = -3.5 dB
        EQ_VOD       : std_logic_vector(2 downto 0) := "011";       -- 0x23/0x2D cikis genligi: 011 = 1000 mVpp
        SIM_DIV      : natural := 1         -- yalniz benzetim
    );
    port (
        clk_50      : in    std_logic;     -- kart osilatoru 50 MHz
        pix_clk      : in    std_logic;     -- PF_CCC 27 MHz
        pll_lock     : in    std_logic;     -- PF_CCC LOCK
        rst_n        : in    std_logic;     -- reset butonu (aktif dusuk)
        test_en      : in    std_logic;     -- UART'tan
        -- MIPI
        rx_clk       : in    std_logic;
        l0_rxd       : in    std_logic_vector(7 downto 0);
        l1_rxd       : in    std_logic_vector(7 downto 0);
        train_done0  : in    std_logic;
        train_done1  : in    std_logic;
        train_rst_n  : out   std_logic;     -- -> AND2 (ya da dogrudan) -> iki MIPI_TRAINING_LITE RESET_N_I:
                                            --    rst_n, RX_CLK_G alaninda senkron birakilmis
        l0_lp_n, l1_lp_n : in std_logic;   -- IOD LP_DATA_N (hat 0 / hat 1)
        cam_rst_n    : out   std_logic;
        cam_scl      : inout std_logic;
        cam_sda      : inout std_logic;
        rt1_rst_n    : out   std_logic;     -- retimer 1 RSTN (I2C'si kamerayla ortak), acik-drenaj
        rt2_rst_n    : out   std_logic;     -- retimer 2 RSTN, acik-drenaj
        rt2_scl      : inout std_logic;     -- retimer 2 SCL
        rt2_sda      : inout std_logic;     -- retimer 2 SDA
        eq_scl       : inout std_logic;     -- DS100BR111 SCL (bank 4, 3.3 V)
        eq_sda       : inout std_logic;     -- DS100BR111 SDA
        -- DisplayPort (transceiver tarafi)
        dpclk        : in    std_logic;
        xcvr_ready   : in    std_logic;
        -- transceiver baslatma
        xcvr_init_done : in  std_logic;     -- PF_INIT_MONITOR XCVR_INIT_DONE
        tx_pll_lock  : in    std_logic;     -- PF_TX_PLL PLL_LOCK
        xcvr_rst_n   : out   std_logic;     -- -> PF_XCVR_ERM LANE0/1_PMA_ARST_N ve LANE0/1_PCS_ARST_N
        dp_lane_data : out   std_logic_vector(63 downto 0);
        dp_lane_k    : out   std_logic_vector(7 downto 0);
        dp_rst_n     : out   std_logic;
        -- LED'ler
        led_init_done    : out std_logic;
        led_error        : out std_logic;
        led_camera       : out std_logic;
        led_display_lock : out std_logic;
        led_dp_on        : out std_logic;
        -- UART icin durum
        stat_chip_id, stat_frames, stat_crc_err, stat_ecc_err, stat_ecc_fix, stat_sync_err, stat_underflow
                         : out std_logic_vector(15 downto 0);
        stat_rt1, stat_rt2 : out std_logic_vector(15 downto 0);   -- retimer 1 / 2: 15..8 REV, 6 verify_err, 5..4 I2C hata kodu, 3 id_err, 2 i2c_err, 1 busy, 0 done
        stat_eq          : out std_logic_vector(15 downto 0);    -- DS100BR111: 15..8 reg 0x51 (0x67), 5..4 I2C hata kodu, 3 id_err, 2 i2c_err, 1 busy, 0 done
        stat_flags       : out std_logic_vector(7 downto 0)
    );
end entity;

architecture rtl of ov2311_dp_top is
    -- kamera tarafi -> ekran tarafi video
    signal video_hsync, video_vsync, video_data_enable, video_vsync_pulse : std_logic;
    signal video_pixels : std_logic_vector(95 downto 0);

    -- transceiver ve training resetleri
    signal transceiver_ready_chain : std_logic_vector(2 downto 0) := (others => '0');
    signal training_reset_chain    : std_logic_vector(2 downto 0) := (others => '0');

    -- DS100BR111
    signal system_async_reset : std_logic;
    signal system_reset       : std_logic;
    signal i2c_reset_n        : std_logic;
    signal redriver_enable          : std_logic;
    signal redriver_enable_previous : std_logic := '0';
    signal command_configure_redriver : std_logic;
    signal redriver_request_valid, redriver_request_ready, redriver_request_read, redriver_register_two_bytes : std_logic;
    signal redriver_device_address   : std_logic_vector(6 downto 0);
    signal redriver_register_address : std_logic_vector(15 downto 0);
    signal redriver_write_value, redriver_read_value : std_logic_vector(7 downto 0);
    signal redriver_request_done     : std_logic;
    signal redriver_request_status   : std_logic_vector(1 downto 0);
    signal redriver_busy, redriver_done, redriver_i2c_error, redriver_id_error : std_logic;
    signal redriver_first_error      : std_logic_vector(1 downto 0);
    signal redriver_information      : std_logic_vector(7 downto 0);
    signal redriver_cmd_valid, redriver_cmd_ready, redriver_cmd_ten : std_logic;
    signal redriver_cmd_addr   : std_logic_vector(9 downto 0);
    signal redriver_cmd_wr_len, redriver_cmd_rd_len : std_logic_vector(7 downto 0);
    signal redriver_wd_valid, redriver_wd_ready, redriver_rd_valid, redriver_rd_ready, redriver_done_pulse : std_logic;
    signal redriver_wd_data, redriver_rd_data : std_logic_vector(7 downto 0);
    signal redriver_status     : std_logic_vector(1 downto 0);
begin
    ---------------------------------------------------------------------------
    -- Transceiver hat reseti: baslatma bitti VE TX PLL kilitli. Referans saat gec
    -- gelirse PLL de gec kilitlenir ve reset o zaman birakilir; kilit duserse yeniden verilir.
    ---------------------------------------------------------------------------
    process(clk_50, rst_n)
    begin
        if rst_n = '0' then
            transceiver_ready_chain <= (others => '0');
        elsif rising_edge(clk_50) then
            transceiver_ready_chain <= transceiver_ready_chain(1 downto 0) & (xcvr_init_done and tx_pll_lock);
        end if;
    end process;
    xcvr_rst_n <= transceiver_ready_chain(2);

    -- MIPI_TRAINING_LITE reseti: rst_n = 0 iken hemen 0, birakilinca 3 rx_clk sonra 1
    process(rx_clk, rst_n)
    begin
        if rst_n = '0' then
            training_reset_chain <= (others => '0');
        elsif rising_edge(rx_clk) then
            training_reset_chain <= training_reset_chain(1 downto 0) & '1';
        end if;
    end process;
    train_rst_n <= training_reset_chain(2);

    ---------------------------------------------------------------------------
    -- Kamera tarafi ve ekran tarafi
    ---------------------------------------------------------------------------
    camera_side : entity work.ov2311_mipi_top
        generic map (CLK_HZ => CLK_HZ, BIT_REVERSE => BIT_REVERSE, TEST_PATTERN => TEST_PATTERN, SCCB_HZ => SCCB_HZ,
                     RETIMER_EN => RETIMER_EN, I2C_TIMEOUT_US => I2C_TIMEOUT_US)
        port map (clk_50 => clk_50, pix_clk => pix_clk, pll_lock => pll_lock, rst_n => rst_n, test_en => test_en,
                  rx_clk => rx_clk, l0_rxd => l0_rxd, l1_rxd => l1_rxd, train_done0 => train_done0, train_done1 => train_done1,
                  l0_lp_n => l0_lp_n, l1_lp_n => l1_lp_n,
                  cam_rst_n => cam_rst_n, cam_scl => cam_scl, cam_sda => cam_sda,
                  rt1_rst_n => rt1_rst_n, rt2_rst_n => rt2_rst_n, rt2_scl => rt2_scl, rt2_sda => rt2_sda,
                  vid_hsync => video_hsync, vid_vsync => video_vsync, vid_de => video_data_enable,
                  vid_pix => video_pixels, vid_vs_pulse => video_vsync_pulse,
                  led_init_done => led_init_done, led_error => led_error, led_camera => led_camera,
                  led_display_lock => led_display_lock,
                  stat_chip_id => stat_chip_id, stat_frames => stat_frames, stat_crc_err => stat_crc_err,
                  stat_ecc_err => stat_ecc_err, stat_ecc_fix => stat_ecc_fix, stat_sync_err => stat_sync_err,
                  stat_underflow => stat_underflow, stat_rt1 => stat_rt1, stat_rt2 => stat_rt2, stat_flags => stat_flags);

    display_side : entity work.display_out
        generic map (CLK_HZ => CLK_HZ, SIM_DIV => SIM_DIV, LANE_SWAP => LANE_SWAP)
        port map (clk_50 => clk_50, pll_lock => pll_lock, rst_n => rst_n, test_en => test_en,
                  pix_clk => pix_clk, dpclk => dpclk, xcvr_ready => xcvr_ready,
                  vid_pix => video_pixels, vid_de => video_data_enable, vid_hsync => video_hsync,
                  vid_vs_pulse => video_vsync_pulse,
                  dp_lane_data => dp_lane_data, dp_lane_k => dp_lane_k, dp_rst_n => dp_rst_n, led_dp_on => led_dp_on);

    ---------------------------------------------------------------------------
    -- DS100BR111 ayari: test_en 0 -> 1 olunca bir kez (kamera yolundan bagimsiz).
    -- Cevap vermezse yalniz stat_eq'da hata gorunur, goruntu yolu durmaz.
    ---------------------------------------------------------------------------
    system_async_reset <= (not pll_lock) or (not rst_n);
    system_reset_sync : entity work.reset_synchronizer
        port map (clk => clk_50, async_reset => system_async_reset, sync_reset => system_reset);
    i2c_reset_n <= not system_reset;

    test_enable_sync : entity work.signal_synchronizer
        port map (clk => clk_50, async_input => test_en, sync_output => redriver_enable);
    process(clk_50)
    begin
        if rising_edge(clk_50) then
            if system_reset = '1' then
                redriver_enable_previous <= '0';
            else
                redriver_enable_previous <= redriver_enable;
            end if;
        end if;
    end process;
    command_configure_redriver <= redriver_enable and not redriver_enable_previous;

    redriver_present : if REDRIVER_EN generate
        redriver_driver : entity work.ds100br111_driver
            generic map (CLK_HZ => CLK_HZ, DEVICE_ADDRESS => EQ_ADDR, EQ_BOOST => EQ_BOOST,
                         DE_EMPHASIS => EQ_DEM, OUTPUT_SWING => EQ_VOD)
            port map (clk => clk_50, reset => system_reset, enable => redriver_enable,
                      command_configure => command_configure_redriver,
                      i2c_request_ready => redriver_request_ready, i2c_request_valid => redriver_request_valid,
                      i2c_request_read => redriver_request_read, i2c_device_address => redriver_device_address,
                      i2c_register_address => redriver_register_address,
                      i2c_register_address_two_bytes => redriver_register_two_bytes,
                      i2c_write_value => redriver_write_value, i2c_request_done => redriver_request_done,
                      i2c_read_value => redriver_read_value, i2c_request_status => redriver_request_status,
                      busy => redriver_busy, done => redriver_done, i2c_error => redriver_i2c_error,
                      first_error_status => redriver_first_error, id_error => redriver_id_error,
                      device_information => redriver_information);

        redriver_bus_access : entity work.i2c_register_access
            port map (clk => clk_50, reset => system_reset,
                      request_valid => redriver_request_valid, request_ready => redriver_request_ready,
                      request_read => redriver_request_read, device_address => redriver_device_address,
                      register_address => redriver_register_address,
                      register_address_two_bytes => redriver_register_two_bytes,
                      write_value => redriver_write_value, request_done => redriver_request_done,
                      read_value => redriver_read_value, request_status => redriver_request_status,
                      cmd_valid => redriver_cmd_valid, cmd_ready => redriver_cmd_ready, cmd_addr => redriver_cmd_addr,
                      cmd_ten => redriver_cmd_ten, cmd_wr_len => redriver_cmd_wr_len, cmd_rd_len => redriver_cmd_rd_len,
                      wd_valid => redriver_wd_valid, wd_ready => redriver_wd_ready, wd_data => redriver_wd_data,
                      rd_valid => redriver_rd_valid, rd_ready => redriver_rd_ready, rd_data => redriver_rd_data,
                      done => redriver_done_pulse, status => redriver_status);

        redriver_bus_master : entity work.i2c_master
            generic map (input_clk => CLK_HZ, bus_clk => 100_000, tmo_us => I2C_TIMEOUT_US)
            port map (clk => clk_50, reset_n => i2c_reset_n,
                      cmd_valid => redriver_cmd_valid, cmd_ready => redriver_cmd_ready, cmd_addr => redriver_cmd_addr,
                      cmd_ten => redriver_cmd_ten, cmd_wr_len => redriver_cmd_wr_len, cmd_rd_len => redriver_cmd_rd_len,
                      wd_valid => redriver_wd_valid, wd_ready => redriver_wd_ready, wd_data => redriver_wd_data,
                      rd_valid => redriver_rd_valid, rd_ready => redriver_rd_ready, rd_data => redriver_rd_data,
                      done => redriver_done_pulse, status => redriver_status,
                      sda => eq_sda, scl => eq_scl);
    end generate;

    redriver_absent : if not REDRIVER_EN generate
        redriver_busy        <= '0';
        redriver_done        <= '0';
        redriver_i2c_error   <= '0';
        redriver_id_error    <= '0';
        redriver_first_error <= "00";
        redriver_information <= (others => '0');
        eq_scl <= 'Z';
        eq_sda <= 'Z';
    end generate;

    stat_eq <= redriver_information & "00" & redriver_first_error &
               redriver_id_error & redriver_i2c_error & redriver_busy & redriver_done;
end architecture;
