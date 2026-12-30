-- -----------------------------------------------------------------------------
-- csi2_rx_top
-- MIPI CSI-2 alici zinciri: OV2311 (2 hat, RAW10) -> kirpma -> satir FIFO'su
-- -> 1280x1024@60 video zamanlamasi (4 piksel/saat, 27 MHz).
-- PF_IOD_GENERIC_RX ve MIPI_TRAINING_LITE bu blogun disindadir; buraya IOD'nin
-- 8 bitlik hat cikislari, RX_CLK_G ve LP_DATA_N pinleri gelir.
--
-- Veri yolu (rx_clk alani):
--   lane_detector (x2) -> byte_aligner (x2) -> lane_merger -> packet_decoder
--   -> raw10_unpacker -> video_cropper -> async_fifo
-- Veri yolu (pix_clk alani):
--   async_fifo -> video_out_4ppc -> DisplayPort TX IP girisi
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_rx_top is
    generic (
        DATA_TYPE : std_logic_vector(5 downto 0) := "101011";   -- RAW10
        -- kirpma (grup = 4 piksel): 1600x1300 -> 1280x1024 ortadan
        CROP_X_OFFSET_GROUPS : natural := 40;
        CROP_WIDTH_GROUPS    : natural := 320;
        CROP_Y_OFFSET_LINES  : natural := 138;
        CROP_HEIGHT_LINES    : natural := 1024;
        -- ekran zamanlamasi, VESA 1280x1024@60 (yatay degerler saat = 4 piksel cinsinden)
        H_ACTIVE : natural := 320;  H_FRONT_PORCH : natural := 12; H_SYNC : natural := 28; H_BACK_PORCH : natural := 62;
        V_ACTIVE : natural := 1024; V_FRONT_PORCH : natural := 1;  V_SYNC : natural := 3;  V_BACK_PORCH : natural := 38;
        IMAGE_X : natural := 0;     IMAGE_Y : natural := 0;        -- goruntu ekrani tam dolduruyor
        FIFO_ADDRESS_WIDTH : natural := 17;   -- 2^17 x 33 bit (kamera satiri 11.3 us, ekran 15.6 us -> ~285 satir birikir)
        START_LEVEL        : natural := 16;
        BIT_REVERSE        : boolean := false
    );
    port (
        rx_clk          : in  std_logic;
        rx_reset        : in  std_logic;
        lane0_byte      : in  std_logic_vector(7 downto 0);
        lane1_byte      : in  std_logic_vector(7 downto 0);
        lane0_lp_n      : in  std_logic;     -- IOD LP_DATA_N
        lane1_lp_n      : in  std_logic;
        pix_clk         : in  std_logic;
        pix_reset       : in  std_logic;
        hsync           : out std_logic;
        vsync           : out std_logic;
        data_enable     : out std_logic;
        dp_pixel_data   : out std_logic_vector(95 downto 0);
        dp_pixel_valid  : out std_logic_vector(3 downto 0);
        dp_vsync_pulse  : out std_logic;
        -- durum (rx_clk alani)
        count_ecc_corrected     : out unsigned(15 downto 0);
        count_ecc_uncorrectable : out unsigned(15 downto 0);
        count_crc_error         : out unsigned(15 downto 0);
        count_frames            : out unsigned(15 downto 0);
        count_sync_error        : out unsigned(15 downto 0);
        fifo_overflow           : out std_logic;   -- kalici
        merger_overflow         : out std_logic;   -- kalici
        -- durum (pix_clk alani)
        display_locked   : out std_logic;
        count_resync     : out unsigned(15 downto 0);
        count_underflow  : out unsigned(15 downto 0);
        count_hold_lines : out unsigned(15 downto 0)
    );
end entity;

architecture rtl of csi2_rx_top is
    -- LP algilayici
    signal lane0_hs_active, lane1_hs_active : std_logic;
    -- bayt hizalayici
    signal lane0_aligned_byte, lane1_aligned_byte   : std_logic_vector(7 downto 0);
    signal lane0_aligned_valid, lane1_aligned_valid : std_logic;
    signal lane0_sync_error, lane1_sync_error       : std_logic;
    -- hat birlestirici
    signal merged_word         : std_logic_vector(15 downto 0);
    signal merged_valid        : std_logic;
    signal packet_end          : std_logic;
    signal merger_overflow_pulse    : std_logic;
    signal merger_overflow_register : std_logic := '0';
    -- paket cozucu
    signal frame_start, frame_end, line_start, line_end : std_logic;
    signal payload_word        : std_logic_vector(15 downto 0);
    signal payload_valid       : std_logic;
    -- RAW10
    signal pixels_8bit         : std_logic_vector(31 downto 0);
    signal pixels_valid        : std_logic;
    signal start_of_line       : std_logic;
    signal unpacker_frame_start : std_logic;
    -- kirpma
    signal cropped_pixels      : std_logic_vector(31 downto 0);
    signal cropped_valid       : std_logic;
    signal cropped_frame_start : std_logic;
    -- FIFO
    signal fifo_write_data     : std_logic_vector(32 downto 0);
    signal fifo_read_data      : std_logic_vector(32 downto 0);
    signal fifo_empty          : std_logic;
    signal fifo_read_enable    : std_logic;
    signal fifo_level          : unsigned(FIFO_ADDRESS_WIDTH downto 0);
    -- sayaclar
    signal frame_counter       : unsigned(15 downto 0) := (others => '0');
    signal sync_error_counter  : unsigned(15 downto 0) := (others => '0');
    -- MIPI tarafi resetteyken FIFO'nun okuma tarafi da resetlenir
    signal rx_reset_in_pix_domain : std_logic;
    signal fifo_read_reset        : std_logic;
begin
    -- MIPI tarafi resete girerse (egitim kaybi) FIFO isaretcileri birbirini
    -- kaybetmesin diye okuma tarafi da resetlenir. Video zamanlamasi calismaya
    -- devam eder (FIFO bosken siyah, sonraki karede yeniden kilitlenir).
    rx_reset_to_pix : entity work.reset_synchronizer
        generic map (STAGES => 3)
        port map (clk => pix_clk, async_reset => rx_reset, sync_reset => rx_reset_in_pix_domain);
    fifo_read_reset <= pix_reset or rx_reset_in_pix_domain;

    lane0_lp : entity work.csi2_lp_detector
        port map (clk => rx_clk, reset => rx_reset, lp_data_n => lane0_lp_n, hs_active => lane0_hs_active,
                  start_of_transmission => open, end_of_transmission => open);
    lane1_lp : entity work.csi2_lp_detector
        port map (clk => rx_clk, reset => rx_reset, lp_data_n => lane1_lp_n, hs_active => lane1_hs_active,
                  start_of_transmission => open, end_of_transmission => open);

    lane0_aligner : entity work.csi2_byte_aligner
        generic map (BIT_REVERSE => BIT_REVERSE)
        port map (clk => rx_clk, reset => rx_reset, hs_active => lane0_hs_active, unaligned_byte => lane0_byte,
                  aligned_byte => lane0_aligned_byte, aligned_valid => lane0_aligned_valid,
                  sync_found => open, sync_error => lane0_sync_error);
    lane1_aligner : entity work.csi2_byte_aligner
        generic map (BIT_REVERSE => BIT_REVERSE)
        port map (clk => rx_clk, reset => rx_reset, hs_active => lane1_hs_active, unaligned_byte => lane1_byte,
                  aligned_byte => lane1_aligned_byte, aligned_valid => lane1_aligned_valid,
                  sync_found => open, sync_error => lane1_sync_error);

    merger : entity work.csi2_lane_merger
        port map (clk => rx_clk, reset => rx_reset,
                  lane0_byte => lane0_aligned_byte, lane0_valid => lane0_aligned_valid,
                  lane1_byte => lane1_aligned_byte, lane1_valid => lane1_aligned_valid,
                  merged_word => merged_word, merged_valid => merged_valid, packet_end => packet_end,
                  overflow => merger_overflow_pulse);

    decoder : entity work.csi2_packet_decoder
        generic map (DATA_TYPE => DATA_TYPE)
        port map (clk => rx_clk, reset => rx_reset, merged_word => merged_word, merged_valid => merged_valid,
                  packet_end => packet_end, frame_start => frame_start, frame_end => frame_end, frame_number => open,
                  line_start => line_start, line_end => line_end, payload_word => payload_word, payload_valid => payload_valid,
                  count_ecc_corrected => count_ecc_corrected, count_ecc_uncorrectable => count_ecc_uncorrectable,
                  count_crc_error => count_crc_error, count_odd_word_count => open,
                  last_word_count => open, last_data_identifier => open);

    unpacker : entity work.raw10_unpacker
        port map (clk => rx_clk, reset => rx_reset, payload_word => payload_word, payload_valid => payload_valid,
                  line_start => line_start, line_end => line_end, frame_start_in => frame_start,
                  pixels_8bit => pixels_8bit, pixels_10bit => open, pixels_valid => pixels_valid,
                  start_of_line => start_of_line, end_of_line => open, frame_start => unpacker_frame_start);

    cropper : entity work.video_cropper
        port map (clk => rx_clk, reset => rx_reset,
                  x_offset_groups => to_unsigned(CROP_X_OFFSET_GROUPS, 11),
                  width_groups    => to_unsigned(CROP_WIDTH_GROUPS, 11),
                  y_offset_lines  => to_unsigned(CROP_Y_OFFSET_LINES, 12),
                  height_lines    => to_unsigned(CROP_HEIGHT_LINES, 12),
                  frame_start => unpacker_frame_start, pixels_in => pixels_8bit, pixels_in_valid => pixels_valid,
                  start_of_line => start_of_line,
                  pixels_out => cropped_pixels, pixels_out_valid => cropped_valid, start_of_window => cropped_frame_start);

    -- sayaclar ve kalici hata bayraklari
    process(rx_clk)
    begin
        if rising_edge(rx_clk) then
            if rx_reset = '1' then
                frame_counter            <= (others => '0');
                sync_error_counter       <= (others => '0');
                merger_overflow_register <= '0';
            else
                if frame_end = '1' then
                    frame_counter <= frame_counter + 1;
                end if;
                if (lane0_sync_error or lane1_sync_error) = '1' then
                    sync_error_counter <= sync_error_counter + 1;
                end if;
                if merger_overflow_pulse = '1' then
                    merger_overflow_register <= '1';
                end if;
            end if;
        end if;
    end process;
    count_frames     <= frame_counter;
    count_sync_error <= sync_error_counter;
    merger_overflow  <= merger_overflow_register;

    -- saat alani gecisi + satir tamponu: kare_basi & 4 piksel
    fifo_write_data <= cropped_frame_start & cropped_pixels;
    line_fifo : entity work.async_fifo
        generic map (DATA_WIDTH => 33, ADDRESS_WIDTH => FIFO_ADDRESS_WIDTH)
        port map (write_clock => rx_clk, write_reset => rx_reset, write_enable => cropped_valid,
                  write_data => fifo_write_data, full => open, overflow => fifo_overflow,
                  read_clock => pix_clk, read_reset => fifo_read_reset, read_enable => fifo_read_enable,
                  read_data => fifo_read_data, empty => fifo_empty, read_level => fifo_level);

    video_timing : entity work.video_out_4ppc
        generic map (H_ACTIVE => H_ACTIVE, H_FRONT_PORCH => H_FRONT_PORCH, H_SYNC => H_SYNC, H_BACK_PORCH => H_BACK_PORCH,
                     V_ACTIVE => V_ACTIVE, V_FRONT_PORCH => V_FRONT_PORCH, V_SYNC => V_SYNC, V_BACK_PORCH => V_BACK_PORCH,
                     IMAGE_X => IMAGE_X, IMAGE_WIDTH => CROP_WIDTH_GROUPS, IMAGE_Y => IMAGE_Y, IMAGE_HEIGHT => CROP_HEIGHT_LINES,
                     START_LEVEL => START_LEVEL, LEVEL_WIDTH => FIFO_ADDRESS_WIDTH + 1)
        port map (clk => pix_clk, reset => pix_reset, fifo_read_data => fifo_read_data, fifo_empty => fifo_empty,
                  fifo_level => fifo_level, fifo_read_enable => fifo_read_enable,
                  hsync => hsync, vsync => vsync, data_enable => data_enable,
                  dp_pixel_data => dp_pixel_data, dp_pixel_valid => dp_pixel_valid, dp_vsync_pulse => dp_vsync_pulse,
                  locked => display_locked, count_resync => count_resync, count_underflow => count_underflow,
                  count_hold_lines => count_hold_lines);
end architecture;
