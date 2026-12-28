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
        vid_de       : in  std_logic;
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
    component dp_transmitter_C0 is
        port (
            VCLK_I, VRST_N_I, DPCLK_I, DPRST_N_I, AUX_CLK_I, AUX_RST_N_I : in std_logic;
            PCLK_I, PRST_N_I : in std_logic;
            PADDR_I   : in  std_logic_vector(15 downto 0);
            PWRITE_I, PSEL_I, PENABLE_I : in std_logic;
            PWDATA_I  : in  std_logic_vector(31 downto 0);
            PRDATA_O  : out std_logic_vector(31 downto 0);
            PREADY_O  : out std_logic;
            PSLVERR_O : out std_logic_vector(1 downto 0);
            ASYNC_MVID_I : in std_logic_vector(23 downto 0);
            INT_O     : out std_logic;
            VSYNC_I   : in  std_logic;
            PIXEL_VAL_I  : in std_logic_vector(3 downto 0);
            PIXEL_DATA_I : in std_logic_vector(95 downto 0);
            HPD_I, AUX_RX_IO_I : in std_logic;
            AUX_TX_EN_O, AUX_TX_IO_O : out std_logic;
            DP_LANE_K_O    : out std_logic_vector(7 downto 0);
            DP_LANE_DATA_O : out std_logic_vector(63 downto 0)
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
    signal pval : std_logic_vector(3 downto 0);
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

    pval <= (others => vid_de);
    u_dptx : dp_transmitter_C0
        port map (VCLK_I => pix_clk, VRST_N_I => pix_n, DPCLK_I => dpclk, DPRST_N_I => dp_n,
                  AUX_CLK_I => clk_50, AUX_RST_N_I => sys_n, PCLK_I => clk_50, PRST_N_I => sys_n,
                  PADDR_I => paddr, PWRITE_I => pwrite, PSEL_I => psel, PENABLE_I => penable,
                  PWDATA_I => pwdata, PRDATA_O => prdata, PREADY_O => pready, PSLVERR_O => pslverr,
                  ASYNC_MVID_I => mvid, INT_O => irq,
                  VSYNC_I => vid_vs_pulse, PIXEL_VAL_I => pval, PIXEL_DATA_I => vid_pix,
                  HPD_I => one, AUX_RX_IO_I => one,          -- kartta HPD/AUX yok: "monitor bagli" kabul
                  AUX_TX_EN_O => aux_en, AUX_TX_IO_O => aux_tx,
                  DP_LANE_K_O => ip_k, DP_LANE_DATA_O => ip_data);
    g_noswap : if not LANE_SWAP generate
        dp_lane_data <= ip_data;
        dp_lane_k    <= ip_k;
    end generate;
    g_swap : if LANE_SWAP generate
        dp_lane_data <= ip_data(31 downto 0) & ip_data(63 downto 32);
        dp_lane_k    <= ip_k(3 downto 0) & ip_k(7 downto 4);
    end generate;
end architecture;
