-- -----------------------------------------------------------------------------
-- csi2_rx_top
-- OV2311 (2 hat MIPI CSI-2, RAW10) -> kirpma -> satir FIFO'su -> video cikisi.
-- OUT_PPC = 4 (varsayilan): DisplayPort TX IP native girisi, 4 piksel/saat @ 27 MHz (1280x1024@60)
--           (dp_pixel_data / dp_pixel_val / dp_vsync).
-- OUT_PPC = 2: even_pix/odd_pix, 2 piksel/saat @ 74.25 MHz (eski arayuz).
-- PF_IOD_GENERIC_RX ve MIPI_TRAINING_LITE bu modulun disinda (SmartDesign'da)
-- olusturulur; buraya IOD'nin 8 bitlik hat cikislari, RX_CLK_G ve LP pinleri gelir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_rx_top is
    generic (
        CFG_DT : std_logic_vector(5 downto 0) := "101011";
        -- kirpma (grup = 4 piksel)
        -- 1600x1300 -> 1280x1024, ortali: x 160..1439 (40. gruptan 320 grup), y 138..1161
        X_OFF_G : natural := 40; W_G : natural := 320; Y_OFF : natural := 138; CROP_H : natural := 1024;
        OUT_PPC : natural := 4;          -- 4: DP TX, 2: even/odd
        -- cikis zamanlama, VESA 1280x1024@60 (108 MHz piksel, 4 ppc -> pix_clk 27 MHz)
        -- yatay SAAT cinsinden (1 saat = 4 piksel): 1280/48/112/248 piksel = 320/12/28/62 saat
        H_ACT : natural := 320;  H_FP : natural := 12; H_SYNC : natural := 28; H_BP : natural := 62;
        V_ACT : natural := 1024; V_FP : natural := 1;  V_SYNC : natural := 3;  V_BP : natural := 38;
        IMG_X : natural := 0; IMG_Y : natural := 0;          -- goruntu ekrani tam dolduruyor
        FIFO_A : natural := 17;          -- 2^17 x 33 bit: kamera satiri 11.3 us, ekran 15.6 us -> ~285 satir birikir
        START_LEVEL : natural := 16;
        BIT_REVERSE : boolean := false
    );
    port (
        rx_clk  : in  std_logic;
        rx_rst  : in  std_logic;
        l0_rxd  : in  std_logic_vector(7 downto 0);
        l1_rxd  : in  std_logic_vector(7 downto 0);
        l0_lp_n, l1_lp_n : in std_logic;   -- IOD LP_DATA_N (hat 0 / hat 1)
        pix_clk : in  std_logic;
        pix_rst : in  std_logic;
        hsync, vsync, de : out std_logic;
        even_pix, odd_pix : out std_logic_vector(23 downto 0);     -- OUT_PPC = 2
        dp_pixel_data : out std_logic_vector(95 downto 0);         -- OUT_PPC = 4
        dp_pixel_val  : out std_logic_vector(3 downto 0);
        dp_vsync      : out std_logic;
        -- durum (rx_clk alani)
        cnt_ecc_corrected, cnt_ecc_error, cnt_crc_error : out unsigned(15 downto 0);
        cnt_frames, cnt_sync_error : out unsigned(15 downto 0);
        fifo_overflow, merger_overflow : out std_logic;
        -- durum (pix_clk alani)
        out_locked : out std_logic;
        cnt_resync, cnt_underflow, cnt_hold_lines : out unsigned(15 downto 0)
    );
end entity;

architecture rtl of csi2_rx_top is
    signal hs0, sot0, eot0, hs1, sot1, eot1 : std_logic;
    signal a0, a1 : std_logic_vector(7 downto 0);
    signal av0, av1, sf0, sf1, se0, se1 : std_logic;
    signal m : std_logic_vector(15 downto 0);
    signal mv, pend : std_logic;
    signal fs, fe, ls, le, pv : std_logic;
    signal pd, fnum, lwc : std_logic_vector(15 downto 0);
    signal ldi : std_logic_vector(7 downto 0);
    signal owc : unsigned(15 downto 0);
    signal p8 : std_logic_vector(31 downto 0);
    signal p10 : std_logic_vector(39 downto 0);
    signal uv, usol, ueol, ufs : std_logic;
    signal cd : std_logic_vector(31 downto 0);
    signal cv, csof : std_logic;
    signal fin, fq : std_logic_vector(32 downto 0);
    signal fempty, frd, ffull : std_logic;
    signal flevel : unsigned(FIFO_A downto 0);
    signal c_fr, c_se : unsigned(15 downto 0) := (others => '0');
    signal prs : std_logic_vector(2 downto 0) := (others => '1');
    signal prst : std_logic;     -- piksel tarafi reseti: pix_rst ya da MIPI tarafi resette
begin
    -- MIPI tarafi resete girerse (egitim kaybi) FIFO'nun okuma tarafi da
    -- resetlenir; yoksa isaretciler birbirini kaybeder. Video zamanlamasi calismaya devam eder
    -- (FIFO bosken siyah, sonraki karede yeniden kilitlenir). Asenkron gir, senkron cik.
    process(pix_clk, rx_rst) begin
        if rx_rst = '1' then prs <= (others => '1');
        elsif rising_edge(pix_clk) then prs <= prs(1 downto 0) & '0'; end if;
    end process;
    prst <= pix_rst or prs(2);

    u_lp0 : entity work.csi2_lp_detector port map (clk => rx_clk, rst => rx_rst, lp_n => l0_lp_n, hs_active => hs0, sot => sot0, eot => eot0);
    u_lp1 : entity work.csi2_lp_detector port map (clk => rx_clk, rst => rx_rst, lp_n => l1_lp_n, hs_active => hs1, sot => sot1, eot => eot1);

    u_al0 : entity work.csi2_byte_aligner generic map (BIT_REVERSE => BIT_REVERSE)
        port map (clk => rx_clk, rst => rx_rst, hs_active => hs0, din => l0_rxd, dout => a0, dout_valid => av0, sync_found => sf0, sync_error => se0);
    u_al1 : entity work.csi2_byte_aligner generic map (BIT_REVERSE => BIT_REVERSE)
        port map (clk => rx_clk, rst => rx_rst, hs_active => hs1, din => l1_rxd, dout => a1, dout_valid => av1, sync_found => sf1, sync_error => se1);

    u_merge : entity work.csi2_lane_merger
        port map (clk => rx_clk, rst => rx_rst, l0_data => a0, l0_valid => av0, l1_data => a1, l1_valid => av1,
                  dout => m, dout_valid => mv, pkt_end => pend, overflow => merger_overflow);

    u_dec : entity work.csi2_packet_decoder generic map (CFG_DT => CFG_DT)
        port map (clk => rx_clk, rst => rx_rst, din => m, din_valid => mv, pkt_end => pend,
                  frame_start => fs, frame_end => fe, frame_num => fnum,
                  line_start => ls, line_end => le, pix_data => pd, pix_valid => pv,
                  cnt_ecc_corrected => cnt_ecc_corrected, cnt_ecc_error => cnt_ecc_error,
                  cnt_crc_error => cnt_crc_error, cnt_odd_wc => owc, last_wc => lwc, last_di => ldi);

    u_unp : entity work.raw10_unpacker
        port map (clk => rx_clk, rst => rx_rst, din => pd, din_valid => pv, line_start => ls, line_end => le,
                  frame_start_in => fs, pix8 => p8, pix10 => p10, pix_valid => uv, sol => usol, eol => ueol, frame_start => ufs);

    u_crop : entity work.video_cropper
        port map (clk => rx_clk, rst => rx_rst,
                  x_off_g => to_unsigned(X_OFF_G, 11), w_g => to_unsigned(W_G, 11),
                  y_off => to_unsigned(Y_OFF, 12), h => to_unsigned(CROP_H, 12),
                  frame_start => ufs, din => p8, din_valid => uv, sol => usol,
                  dout => cd, dout_valid => cv, sof => csof);

    process(rx_clk)
    begin
        if rising_edge(rx_clk) then
            if rx_rst = '1' then c_fr <= (others => '0'); c_se <= (others => '0');
            else
                if fe = '1' then c_fr <= c_fr + 1; end if;
                if (se0 or se1) = '1' then c_se <= c_se + 1; end if;
            end if;
        end if;
    end process;
    cnt_frames <= c_fr; cnt_sync_error <= c_se;

    -- saat alani gecisi + satir tamponu
    fin <= csof & cd;
    u_fifo : entity work.async_fifo generic map (W => 33, A => FIFO_A)
        port map (wclk => rx_clk, wrst => rx_rst, wr_en => cv, din => fin, full => ffull, overflow => fifo_overflow,
                  rclk => pix_clk, rrst => prst, rd_en => frd, dout => fq, empty => fempty, rd_level => flevel);

    g2 : if OUT_PPC = 2 generate
        u_vout : entity work.video_out_2ppc
            generic map (H_ACT => H_ACT, H_FP => H_FP, H_SYNC => H_SYNC, H_BP => H_BP,
                         V_ACT => V_ACT, V_FP => V_FP, V_SYNC => V_SYNC, V_BP => V_BP,
                         IMG_X => IMG_X, IMG_W => W_G * 2, IMG_Y => IMG_Y, IMG_H => CROP_H,
                         START_LEVEL => START_LEVEL, LVLW => FIFO_A + 1)
            port map (clk => pix_clk, rst => pix_rst, fifo_dout => fq, fifo_empty => fempty, fifo_level => flevel, fifo_rd => frd,
                      hsync => hsync, vsync => vsync, de => de, even_pix => even_pix, odd_pix => odd_pix,
                      locked => out_locked, cnt_resync => cnt_resync, cnt_underflow => cnt_underflow, cnt_hold_lines => cnt_hold_lines);
        dp_pixel_data <= (others => '0'); dp_pixel_val <= "0000"; dp_vsync <= '0';
    end generate;

    g4 : if OUT_PPC = 4 generate
        u_vout : entity work.video_out_4ppc
            generic map (H_ACT => H_ACT, H_FP => H_FP, H_SYNC => H_SYNC, H_BP => H_BP,
                         V_ACT => V_ACT, V_FP => V_FP, V_SYNC => V_SYNC, V_BP => V_BP,
                         IMG_X => IMG_X, IMG_W => W_G, IMG_Y => IMG_Y, IMG_H => CROP_H,
                         START_LEVEL => START_LEVEL, LVLW => FIFO_A + 1)
            port map (clk => pix_clk, rst => pix_rst, fifo_dout => fq, fifo_empty => fempty, fifo_level => flevel, fifo_rd => frd,
                      hsync => hsync, vsync => vsync, de => de,
                      dp_pixel_data => dp_pixel_data, dp_pixel_val => dp_pixel_val, dp_vsync => dp_vsync,
                      locked => out_locked, cnt_resync => cnt_resync, cnt_underflow => cnt_underflow, cnt_hold_lines => cnt_hold_lines);
        even_pix <= (others => '0'); odd_pix <= (others => '0');
    end generate;
end architecture;
