-- -----------------------------------------------------------------------------
-- video_cropper
-- 4 piksellik gruplar halinde gelen kareden bir pencere keser.
--   x_offset_groups, width_groups : grup (4 piksel) cinsinden
--   y_offset_lines, height_lines  : satir cinsinden
-- Varsayilan kullanim: 1600x1300 -> 1280x1024 ortadan
--   (x_offset_groups = 40, width_groups = 320, y_offset_lines = 138, height_lines = 1024).
-- Her grup icin konumu (column_counter, line_counter) tutulur; pencerenin icindeyse disari verilir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity video_cropper is
    port (
        clk              : in  std_logic;
        reset            : in  std_logic;
        x_offset_groups  : in  unsigned(10 downto 0);
        width_groups     : in  unsigned(10 downto 0);
        y_offset_lines   : in  unsigned(11 downto 0);
        height_lines     : in  unsigned(11 downto 0);
        frame_start      : in  std_logic;
        pixels_in        : in  std_logic_vector(31 downto 0);
        pixels_in_valid  : in  std_logic;
        start_of_line    : in  std_logic;
        pixels_out       : out std_logic_vector(31 downto 0);
        pixels_out_valid : out std_logic;
        start_of_window  : out std_logic    -- pencerenin ilk grubu (kare basi)
    );
end entity;

architecture rtl of video_cropper is
    signal line_counter         : unsigned(11 downto 0) := (others => '0');
    signal column_counter       : unsigned(10 downto 0) := (others => '0');
    signal first_line_seen      : std_logic := '0';
    signal pixels_out_register  : std_logic_vector(31 downto 0) := (others => '0');
begin
    pixels_out <= pixels_out_register;

    process(clk)
        variable column : unsigned(10 downto 0);   -- bu grubun sutunu
        variable line   : unsigned(11 downto 0);   -- bu grubun satiri
    begin
        if rising_edge(clk) then
            if start_of_line = '1' then
                column := (others => '0');
                if first_line_seen = '1' then
                    line := line_counter + 1;
                else
                    line := (others => '0');
                end if;
            else
                column := column_counter;
                line   := line_counter;
            end if;
            pixels_out_valid <= '0';
            start_of_window  <= '0';
            if reset = '1' or frame_start = '1' then
                first_line_seen <= '0';
                line_counter    <= (others => '0');
                column_counter  <= (others => '0');
            elsif pixels_in_valid = '1' then
                column_counter <= column + 1;
                line_counter   <= line;
                if start_of_line = '1' then
                    first_line_seen <= '1';
                end if;
                if column >= x_offset_groups and column < x_offset_groups + width_groups and
                   line >= y_offset_lines and line < y_offset_lines + height_lines then
                    pixels_out_register <= pixels_in;
                    pixels_out_valid    <= '1';
                    if column = x_offset_groups and line = y_offset_lines then
                        start_of_window <= '1';
                    end if;
                end if;
            end if;
        end if;
    end process;
end architecture;
