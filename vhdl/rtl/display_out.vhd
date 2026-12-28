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
    signal ip_data : std_logic_vector(63 downto 0);
    signal ip_k    : std_logic_vector(7 downto 0);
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

    signal arst, dp_arst : std_logic;
    signal rs_sys, rs_pix, rs_dp : std_logic_vector(3 downto 0) := (others => '1');
    signal rst_sys, rst_pix, rst_dp : std_logic;
    signal sys_n, pix_n, dp_n : std_logic;
    signal en_s : std_logic_vector(2 downto 0) := "000";
    signal start : std_logic;
    signal paddr : std_logic_vector(15 downto 0);
    signal psel, penable, pwrite, pready, irq, aux_en, aux_tx : std_logic;
    signal pwdata, prdata : std_logic_vector(31 downto 0);
    signal pslverr : std_logic_vector(1 downto 0);
    signal mvid : std_logic_vector(23 downto 0);
    signal one : std_logic;
begin
    one <= '1';
    -- resetler
    arst    <= (not pll_lock) or (not rst_n);
    dp_arst <= arst or not xcvr_ready;
    process(clk_50, arst) begin
        if arst = '1' then rs_sys <= (others => '1'); elsif rising_edge(clk_50) then rs_sys <= rs_sys(2 downto 0) & '0'; end if;
    end process;
    process(pix_clk, arst) begin
        if arst = '1' then rs_pix <= (others => '1'); elsif rising_edge(pix_clk) then rs_pix <= rs_pix(2 downto 0) & '0'; end if;
    end process;
    process(dpclk, dp_arst) begin
        if dp_arst = '1' then rs_dp <= (others => '1'); elsif rising_edge(dpclk) then rs_dp <= rs_dp(2 downto 0) & '0'; end if;
    end process;
    rst_sys <= rs_sys(3); rst_pix <= rs_pix(3); rst_dp <= rs_dp(3);
    sys_n <= not rst_sys; pix_n <= not rst_pix; dp_n <= not rst_dp;
    dp_rst_n <= dp_n;

    -- test_en yukselen kenari -> diziyi baslat
    process(clk_50) begin
        if rising_edge(clk_50) then en_s <= en_s(1 downto 0) & test_en; end if;
    end process;
    start <= en_s(1) and not en_s(2);

    u_ctrl : entity work.dp_noaux_ctrl
        generic map (CLK_HZ => CLK_HZ, LANES => 2, LINK_BW => LINK_BW, SIM_DIV => SIM_DIV)
        port map (clk => clk_50, rst => rst_sys, start => start,
                  paddr => paddr, psel => psel, penable => penable, pwrite => pwrite, pwdata => pwdata,
                  pready => pready, video_on => led_dp_on);

    u_mvid : entity work.dp_mvid_meter
        port map (vclk => pix_clk, vrst => rst_pix, dpclk => dpclk, dprst => rst_dp, mvid => mvid, valid => open);

    u_dptx : dp_transmitter_C0
        port map (async_mvid_i => mvid, aux_clk_i => clk_50, aux_rst_n_i => sys_n,
                  aux_rx_io_i => one, hpd_i => one,          -- kartta HPD/AUX yok: "monitor bagli" kabul
                  dpclk_i => dpclk, dprst_n_i => dp_n,
                  hsync_i => vid_hsync,
                  paddr_i => paddr, pclk_i => clk_50, penable_i => penable,
                  pixel_data_i => vid_pix, pixel_val_i => vid_de,
                  prst_n_i => sys_n, psel_i => psel, pwdata_i => pwdata, pwrite_i => pwrite,
                  vclk_i => pix_clk, vrst_n_i => pix_n, vsync_i => vid_vs_pulse,
                  aux_tx_en_o => aux_en, aux_tx_io_o => aux_tx,
                  dp_lane_data_o => ip_data, dp_lane_k_o => ip_k,
                  int_o => irq, prdata_o => prdata, pready_o => pready, pslverr_o => pslverr);
    g_noswap : if not LANE_SWAP generate
        dp_lane_data <= ip_data;
        dp_lane_k    <= ip_k;
    end generate;
    g_swap : if LANE_SWAP generate
        dp_lane_data <= ip_data(31 downto 0) & ip_data(63 downto 32);
        dp_lane_k    <= ip_k(3 downto 0) & ip_k(7 downto 4);
    end generate;
end architecture;
