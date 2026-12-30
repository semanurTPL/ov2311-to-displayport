-- -----------------------------------------------------------------------------
-- display_out
-- Ekran cikis blogu: ov2311_mipi_top'un video cikisini DisplayPort hat verisine
-- cevirir. Icinde:
--   dp_transmitter_C0 : Microchip DisplayPort Tx IP (Libero Catalog'dan uretilir)
--   dp_noaux_ctrl     : IP'yi APB uzerinden ayarlar (AUX'suz sabit sira)
--   dp_mvid_meter     : asenkron saat modu icin Mvid olcumu
-- Cikan dp_lane_data / dp_lane_k, SmartDesign'da 2 adet pcs_encoder (8b/10b) ve
-- PF_XCVR_ERM uzerinden DISP0 / DISP1 pinlerine gider.
-- test_en her 0 -> 1 oldugunda link dizisi (TPS1 -> TPS2 -> video) bastan calisir.
-- Saat alanlari: clk_50 (APB, AUX), pix_clk (video girisi), dpclk (hat verisi).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity display_out is
    generic (
        CLK_HZ   : natural := 50_000_000;
        LINK_BW  : natural := 16#0A#;      -- 0x0A = 2.7 Gbps/hat (DPCLK 67.5 MHz)
        SIM_DIV  : natural := 1;
        -- DP hat sirasi. false: IP kilavuzu (DS50003523B Tablo 4-10): hat L = DP_LANE_DATA_O[32L+31:32L].
        -- true: iki 32 bitlik dilim yer degistirir (Microchip DP referans tasariminda hat 0 en ust dilimde).
        LANE_SWAP : boolean := false
    );
    port (
        clk_50      : in  std_logic;   -- APB ve AUX saati (50 MHz)
        pll_lock     : in  std_logic;
        rst_n        : in  std_logic;
        test_en      : in  std_logic;
        pix_clk      : in  std_logic;   -- 27 MHz (DP TX VCLK)
        dpclk        : in  std_logic;   -- PF_XCVR_ERM hat 0 TX_CLK (67.5 MHz)
        xcvr_ready   : in  std_logic;   -- PF_XCVR_ERM TX_READY (iki hat VE'lenmis)
        vid_pix      : in  std_logic_vector(95 downto 0);
        vid_de       : in  std_logic;   -- -> pixel_val_i (1 = gecerli 4 piksel)
        vid_hsync    : in  std_logic;   -- -> hsync_i (1'de aktif, her satirda bir darbe)
        vid_vs_pulse : in  std_logic;
        dp_lane_data : out std_logic_vector(63 downto 0);   -- 31..0 -> pcs_encoder_0 (DISP0), 63..32 -> pcs_encoder_1 (DISP1)
        dp_lane_k    : out std_logic_vector(7 downto 0);    -- 3..0  -> pcs_encoder_0,         7..4   -> pcs_encoder_1
        dp_rst_n     : out std_logic;                       -- -> pcs_encoder RESET_N / EPCS_TxRSTn
        led_dp_on    : out std_logic                        -- dizi bitti, video yayinda
    );
end entity;

architecture rtl of display_out is
    signal transmitter_lane_data : std_logic_vector(63 downto 0);
    signal transmitter_lane_k    : std_logic_vector(7 downto 0);
    -- IP 2.1.0'in urettigi Verilog modulu (component/work/dp_transmitter_C0/dp_transmitter_C0.v)
    -- ile ayni port adlari (kucuk harf), ayni sira ve genislikler.
    component dp_transmitter_C0 is
        port (
            async_mvid_i : in  std_logic_vector(23 downto 0);
            aux_clk_i    : in  std_logic;
            aux_rst_n_i  : in  std_logic;
            aux_rx_io_i  : in  std_logic;
            dpclk_i      : in  std_logic;
            dprst_n_i    : in  std_logic;
            hpd_i        : in  std_logic;
            hsync_i      : in  std_logic;
            paddr_i      : in  std_logic_vector(15 downto 0);
            pclk_i       : in  std_logic;
            penable_i    : in  std_logic;
            pixel_data_i : in  std_logic_vector(95 downto 0);
            pixel_val_i  : in  std_logic;
            prst_n_i     : in  std_logic;
            psel_i       : in  std_logic;
            pwdata_i     : in  std_logic_vector(31 downto 0);
            pwrite_i     : in  std_logic;
            vclk_i       : in  std_logic;
            vrst_n_i     : in  std_logic;
            vsync_i      : in  std_logic;
            aux_tx_en_o  : out std_logic;
            aux_tx_io_o  : out std_logic;
            dp_lane_data_o : out std_logic_vector(63 downto 0);
            dp_lane_k_o  : out std_logic_vector(7 downto 0);
            int_o        : out std_logic;
            prdata_o     : out std_logic_vector(31 downto 0);
            pready_o     : out std_logic;
            pslverr_o    : out std_logic_vector(1 downto 0)
        );
    end component;

    -- resetler
    signal system_async_reset : std_logic;
    signal link_async_reset   : std_logic;
    signal system_reset       : std_logic;   -- clk_50 alani
    signal pixel_reset        : std_logic;   -- pix_clk alani
    signal link_reset         : std_logic;   -- dpclk alani
    signal system_reset_n, pixel_reset_n, link_reset_n : std_logic;
    -- test_en kenari
    signal test_enable_sync     : std_logic;
    signal test_enable_previous : std_logic := '0';
    signal start_link_sequence  : std_logic;
    -- APB (dp_noaux_ctrl -> IP)
    signal apb_address : std_logic_vector(15 downto 0);
    signal apb_select, apb_enable, apb_write, apb_ready : std_logic;
    signal apb_write_data, apb_read_data : std_logic_vector(31 downto 0);
    signal apb_slave_error : std_logic_vector(1 downto 0);
    -- diger IP baglantilari
    signal measured_mvid : std_logic_vector(23 downto 0);
    signal interrupt, aux_transmit_enable, aux_transmit_data : std_logic;
    signal constant_one  : std_logic;
begin
    constant_one <= '1';

    ---------------------------------------------------------------- resetler
    system_async_reset <= (not pll_lock) or (not rst_n);
    link_async_reset   <= system_async_reset or not xcvr_ready;
    system_reset_sync : entity work.reset_synchronizer
        port map (clk => clk_50, async_reset => system_async_reset, sync_reset => system_reset);
    pixel_reset_sync : entity work.reset_synchronizer
        port map (clk => pix_clk, async_reset => system_async_reset, sync_reset => pixel_reset);
    link_reset_sync : entity work.reset_synchronizer
        port map (clk => dpclk, async_reset => link_async_reset, sync_reset => link_reset);
    system_reset_n <= not system_reset;
    pixel_reset_n  <= not pixel_reset;
    link_reset_n   <= not link_reset;
    dp_rst_n       <= link_reset_n;

    ------------------------------------------- test_en yukselen kenari -> diziyi baslat
    test_enable_to_system : entity work.signal_synchronizer
        port map (clk => clk_50, async_input => test_en, sync_output => test_enable_sync);
    process(clk_50)
    begin
        if rising_edge(clk_50) then
            test_enable_previous <= test_enable_sync;
        end if;
    end process;
    start_link_sequence <= test_enable_sync and not test_enable_previous;

    link_controller : entity work.dp_noaux_ctrl
        generic map (CLK_HZ => CLK_HZ, LANES => 2, LINK_BW => LINK_BW, SIM_DIV => SIM_DIV)
        port map (clk => clk_50, reset => system_reset, start => start_link_sequence,
                  apb_address => apb_address, apb_select => apb_select, apb_enable => apb_enable,
                  apb_write => apb_write, apb_write_data => apb_write_data, apb_ready => apb_ready,
                  video_on => led_dp_on);

    mvid_meter : entity work.dp_mvid_meter
        port map (pixel_clock => pix_clk, pixel_reset => pixel_reset, link_clock => dpclk, link_reset => link_reset,
                  mvid => measured_mvid, mvid_valid => open);

    transmitter : dp_transmitter_C0
        port map (async_mvid_i => measured_mvid, aux_clk_i => clk_50, aux_rst_n_i => system_reset_n,
                  aux_rx_io_i => constant_one, hpd_i => constant_one,   -- kartta HPD/AUX yok: "monitor bagli" kabul
                  dpclk_i => dpclk, dprst_n_i => link_reset_n,
                  hsync_i => vid_hsync,
                  paddr_i => apb_address, pclk_i => clk_50, penable_i => apb_enable,
                  pixel_data_i => vid_pix, pixel_val_i => vid_de,
                  prst_n_i => system_reset_n, psel_i => apb_select, pwdata_i => apb_write_data, pwrite_i => apb_write,
                  vclk_i => pix_clk, vrst_n_i => pixel_reset_n, vsync_i => vid_vs_pulse,
                  aux_tx_en_o => aux_transmit_enable, aux_tx_io_o => aux_transmit_data,
                  dp_lane_data_o => transmitter_lane_data, dp_lane_k_o => transmitter_lane_k,
                  int_o => interrupt, prdata_o => apb_read_data, pready_o => apb_ready, pslverr_o => apb_slave_error);

    keep_lane_order : if not LANE_SWAP generate
        dp_lane_data <= transmitter_lane_data;
        dp_lane_k    <= transmitter_lane_k;
    end generate;
    swap_lane_order : if LANE_SWAP generate
        dp_lane_data <= transmitter_lane_data(31 downto 0) & transmitter_lane_data(63 downto 32);
        dp_lane_k    <= transmitter_lane_k(3 downto 0) & transmitter_lane_k(7 downto 4);
    end generate;
end architecture;
