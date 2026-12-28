-- -----------------------------------------------------------------------------
-- ov2311_dp_top
-- Kendi yazdigimiz mantigin en ust blogu = ov2311_mipi_top + display_out.
-- SmartDesign'da bu blok Microchip IP'leriyle baglanir (kilavuza bakin):
--   PF_CCC (50 MHz giris)  -> pix_clk 27 MHz, cam_xclk 24 MHz, LOCK
--   PF_IOD_GENERIC_RX + 2 x MIPI_TRAINING_LITE -> rx_clk, l0/l1_rxd, train_done
--   2 x pcs_encoder + PF_XCVR_ERM (+ PF_TX_PLL, PF_XCVR_REF_CLK) -> DISP0 / DISP1
--   + DS100BR111 DP redriver ayari (kendi I2C hatti, SMBus adresi 0x5B, 3.3 V)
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
        TEST_PATTERN : boolean := false;
        LANE_SWAP    : boolean := false;    -- DP hat sirasi: false = IP kilavuzu, true = DISP0/DISP1 verisi yer degistirir    -- true: sensorun kendi test deseni (lens/isiktan bagimsiz)
        SCCB_HZ      : natural := 100_000;
        RETIMER_EN   : boolean := true;     -- kartta iki SN65DPHY440 retimer var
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
        stat_rt1, stat_rt2 : out std_logic_vector(15 downto 0);   -- retimer 1 / 2: 15..8 REV, 3 id_err, 2 ack_err, 1 busy, 0 done
        stat_eq          : out std_logic_vector(15 downto 0);    -- DS100BR111: 15..8 reg 0x51 (0x67), 3 id_err, 2 ack_err, 1 busy, 0 done
        stat_flags       : out std_logic_vector(7 downto 0)
    );
end entity;

architecture rtl of ov2311_dp_top is
    signal hs, vs, de, vsp : std_logic;
    signal pix : std_logic_vector(95 downto 0);
    -- DS100BR111 islem listesi: 0x51 = 0x67 mi (cip kimligi), 0x06 = 0x18 (register yazmayi ac),
    -- EQ, de-emphasis ve VOD kanal A ve B'ye
    constant EQ_SEQ : std_logic_vector :=
        x"15167" & x"00618" & x"00F" & EQ_BOOST & x"016" & EQ_BOOST &
        x"011" & "10000" & EQ_DEM & x"018" & "10000" & EQ_DEM &
        x"023" & "000" & EQ_VOD & "00" & x"02D" & "101" & EQ_VOD & "01" & x"F0000";
    signal eq_en_s : std_logic_vector(1 downto 0) := "00";
    signal eq_rs   : std_logic_vector(3 downto 0) := (others => '1');
    signal eq_rst, eq_started, eq_start : std_logic := '0';
    signal eq_scl_low, eq_sda_low, eq_busy, eq_done, eq_ack, eq_id : std_logic;
    signal eq_val  : std_logic_vector(7 downto 0);
    signal eq_sda_i : std_logic;
    signal trs : std_logic_vector(2 downto 0) := (others => '0');
    signal xr_s : std_logic_vector(2 downto 0) := (others => '0');
begin
    -- transceiver lane reseti: baslatma bitti + TX PLL kilitli. Referans saat gec gelirse
    -- PLL de gec kilitlenir ve reset o zaman birakilir; kilit duserse reset yeniden verilir.
    process(clk_50, rst_n) begin
        if rst_n = '0' then xr_s <= (others => '0');
        elsif rising_edge(clk_50) then xr_s <= xr_s(1 downto 0) & (xcvr_init_done and tx_pll_lock); end if;
    end process;
    xcvr_rst_n <= xr_s(2);

    -- training reseti: rst_n = 0 iken hemen 0, birakilinca 3 rx_clk sonra 1
    process(rx_clk, rst_n) begin
        if rst_n = '0' then trs <= (others => '0');
        elsif rising_edge(rx_clk) then trs <= trs(1 downto 0) & '1'; end if;
    end process;
    train_rst_n <= trs(2);

    u_cam : entity work.ov2311_mipi_top
        generic map (CLK_HZ => CLK_HZ, BIT_REVERSE => BIT_REVERSE, TEST_PATTERN => TEST_PATTERN, SCCB_HZ => SCCB_HZ,
                    RETIMER_EN => RETIMER_EN)
        port map (clk_50 => clk_50, pix_clk => pix_clk, pll_lock => pll_lock, rst_n => rst_n, test_en => test_en,
                  rx_clk => rx_clk, l0_rxd => l0_rxd, l1_rxd => l1_rxd, train_done0 => train_done0, train_done1 => train_done1,
                  l0_lp_n => l0_lp_n, l1_lp_n => l1_lp_n,
                  cam_rst_n => cam_rst_n, cam_scl => cam_scl, cam_sda => cam_sda,
                  rt1_rst_n => rt1_rst_n, rt2_rst_n => rt2_rst_n, rt2_scl => rt2_scl, rt2_sda => rt2_sda,
                  vid_hsync => hs, vid_vsync => vs, vid_de => de, vid_pix => pix, vid_vs_pulse => vsp,
                  led_init_done => led_init_done, led_error => led_error, led_camera => led_camera,
                  led_display_lock => led_display_lock,
                  stat_chip_id => stat_chip_id, stat_frames => stat_frames, stat_crc_err => stat_crc_err,
                  stat_ecc_err => stat_ecc_err, stat_ecc_fix => stat_ecc_fix, stat_sync_err => stat_sync_err,
                  stat_underflow => stat_underflow, stat_rt1 => stat_rt1, stat_rt2 => stat_rt2, stat_flags => stat_flags);

    u_disp : entity work.display_out
        generic map (CLK_HZ => CLK_HZ, SIM_DIV => SIM_DIV, LANE_SWAP => LANE_SWAP)
        port map (clk_50 => clk_50, pll_lock => pll_lock, rst_n => rst_n, test_en => test_en,
                  pix_clk => pix_clk, dpclk => dpclk, xcvr_ready => xcvr_ready,
                  vid_pix => pix, vid_de => de, vid_hsync => hs, vid_vs_pulse => vsp,
                  dp_lane_data => dp_lane_data, dp_lane_k => dp_lane_k, dp_rst_n => dp_rst_n, led_dp_on => led_dp_on);

    -- DS100BR111 ayari: test_en 0 -> 1 olunca bir kez (kamera yolundan bagimsiz).
    -- Cevap vermezse yalniz stat_eq'da hata gorunur, goruntu yolu durmaz.
    g_eq : if REDRIVER_EN generate
        process(clk_50, pll_lock, rst_n) begin
            if pll_lock = '0' or rst_n = '0' then eq_rs <= (others => '1');
            elsif rising_edge(clk_50) then eq_rs <= eq_rs(2 downto 0) & '0'; end if;
        end process;
        process(clk_50) begin
            if rising_edge(clk_50) then
                eq_en_s <= eq_en_s(0) & test_en;
                eq_start <= '0';
                if eq_rst = '1' then eq_started <= '0';
                elsif eq_started = '0' then eq_started <= '1'; eq_start <= '1'; end if;
            end if;
        end process;
        eq_rst <= eq_rs(3) or not eq_en_s(1);
        u_eq : entity work.i2c_reg_init
            generic map (CLK_HZ => CLK_HZ, SCL_HZ => 100_000, DEV_ADDR => EQ_ADDR, RST_WAIT_US => 100, SEQ => EQ_SEQ)
            port map (clk => clk_50, rst => eq_rst, start => eq_start, rst_n_out => open,
                      scl_low => eq_scl_low, sda_low => eq_sda_low, sda_in => eq_sda_i,
                      busy => eq_busy, done => eq_done, ack_error => eq_ack, id_error => eq_id, rd_val => eq_val);
    end generate;
    g_noeq : if not REDRIVER_EN generate
        eq_scl_low <= '0'; eq_sda_low <= '0'; eq_busy <= '0'; eq_done <= '0'; eq_ack <= '0'; eq_id <= '0';
        eq_val <= (others => '0');
    end generate;
    eq_scl  <= '0' when eq_scl_low = '1' else 'Z';
    eq_sda  <= '0' when eq_sda_low = '1' else 'Z';
    eq_sda_i <= to_x01(eq_sda);
    stat_eq <= eq_val & "0000" & eq_id & eq_ack & eq_busy & eq_done;
end architecture;
