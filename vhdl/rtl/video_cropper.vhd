-- -----------------------------------------------------------------------------
-- video_cropper
-- 4 piksellik gruplar halinde gelen kareden bir pencere keser.
-- x_off_g ve w_g grup (4 piksel) cinsinden, y_off ve h satir cinsinden.
-- Varsayilan kullanim: 1600x1300 -> 1280x1024, x_off_g = 40, y_off = 138 (ortali).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity video_cropper is
    port (
        clk         : in  std_logic;
        rst         : in  std_logic;
        x_off_g     : in  unsigned(10 downto 0);
        w_g         : in  unsigned(10 downto 0);
        y_off       : in  unsigned(11 downto 0);
        h           : in  unsigned(11 downto 0);
        frame_start : in  std_logic;
        din         : in  std_logic_vector(31 downto 0);
        din_valid   : in  std_logic;
        sol         : in  std_logic;
        dout        : out std_logic_vector(31 downto 0) := (others => '0');
        dout_valid  : out std_logic;
        sof         : out std_logic    -- pencerenin ilk grubu
    );
end entity;

architecture rtl of video_cropper is
    signal y               : unsigned(11 downto 0) := (others => '0');
    signal x               : unsigned(10 downto 0) := (others => '0');
    signal first_line_seen : std_logic := '0';
begin
    process(clk)
        variable xc : unsigned(10 downto 0);
        variable yc : unsigned(11 downto 0);
    begin
        if rising_edge(clk) then
            if sol = '1' then
                xc := (others => '0');
                if first_line_seen = '1' then yc := y + 1; else yc := (others => '0'); end if;
            else
                xc := x; yc := y;
            end if;
            dout_valid <= '0';
            sof        <= '0';
            if rst = '1' or frame_start = '1' then
                first_line_seen <= '0';
                y <= (others => '0'); x <= (others => '0');
            elsif din_valid = '1' then
                x <= xc + 1;
                y <= yc;
                if sol = '1' then first_line_seen <= '1'; end if;
                if xc >= x_off_g and xc < x_off_g + w_g and yc >= y_off and yc < y_off + h then
                    dout       <= din;
                    dout_valid <= '1';
                    if xc = x_off_g and yc = y_off then sof <= '1'; end if;
                end if;
            end if;
        end if;
    end process;
end architecture;
