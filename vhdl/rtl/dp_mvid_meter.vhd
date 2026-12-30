-- -----------------------------------------------------------------------------
-- dp_mvid_meter
-- Asenkron saat modu icin Mvid olcer (DP TX IP ASYNC_MVID_I girisi, link saati alani).
--   Mvid / Nvid = f_piksel / f_link_sembol
--   f_piksel = 4 * pixel_clock (4 piksel/saat), f_link_sembol = 4 * link_clock
--   => NVID link saati cevrimi icinde sayilan piksel saati cevrimi dogrudan Mvid'dir.
-- Piksel saati alaninda serbest gray sayac; link saati alaninda 2 flopla senkronlanir,
-- her olcum penceresinin sonunda fark alinir.
-- Kamera/ekran saati ile DP referans saati farkli osilatorlerden gelse de dogru calisir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity dp_mvid_meter is
    generic (
        NVID          : natural := 32768;
        COUNTER_WIDTH : natural := 20
    );
    port (
        pixel_clock : in  std_logic;
        pixel_reset : in  std_logic;
        link_clock  : in  std_logic;
        link_reset  : in  std_logic;
        mvid        : out std_logic_vector(23 downto 0);
        mvid_valid  : out std_logic
    );
end entity;

architecture rtl of dp_mvid_meter is
    signal pixel_counter_binary : unsigned(COUNTER_WIDTH - 1 downto 0) := (others => '0');
    signal pixel_counter_gray   : std_logic_vector(COUNTER_WIDTH - 1 downto 0) := (others => '0');
    signal gray_sync1, gray_sync2 : std_logic_vector(COUNTER_WIDTH - 1 downto 0) := (others => '0');
    signal window_counter       : natural range 0 to NVID - 1 := 0;
    signal previous_count       : unsigned(COUNTER_WIDTH - 1 downto 0) := (others => '0');
    signal first_window         : std_logic := '1';
    signal mvid_register        : std_logic_vector(23 downto 0) := (others => '0');
    signal valid_register       : std_logic := '0';
    attribute syn_preserve : boolean;
    attribute syn_preserve of gray_sync1, gray_sync2 : signal is true;

    function gray_to_binary(gray : std_logic_vector) return unsigned is
        variable binary : unsigned(gray'range);
    begin
        binary(gray'high) := gray(gray'high);
        for bit_number in gray'high - 1 downto gray'low loop
            binary(bit_number) := binary(bit_number + 1) xor gray(bit_number);
        end loop;
        return binary;
    end function;
begin
    pixel_counter_process : process(pixel_clock)
        variable next_count : unsigned(COUNTER_WIDTH - 1 downto 0);
    begin
        if rising_edge(pixel_clock) then
            if pixel_reset = '1' then
                pixel_counter_binary <= (others => '0');
                pixel_counter_gray   <= (others => '0');
            else
                next_count := pixel_counter_binary + 1;
                pixel_counter_binary <= next_count;
                pixel_counter_gray   <= std_logic_vector(next_count xor shift_right(next_count, 1));
            end if;
        end if;
    end process;

    measure_process : process(link_clock)
        variable current_count : unsigned(COUNTER_WIDTH - 1 downto 0);
    begin
        if rising_edge(link_clock) then
            gray_sync1 <= pixel_counter_gray;
            gray_sync2 <= gray_sync1;
            if link_reset = '1' then
                window_counter <= 0;
                first_window   <= '1';
                valid_register <= '0';
                mvid_register  <= (others => '0');
                previous_count <= (others => '0');
            elsif window_counter = NVID - 1 then
                window_counter <= 0;
                current_count  := gray_to_binary(gray_sync2);
                previous_count <= current_count;
                if first_window = '0' then
                    mvid_register  <= std_logic_vector(resize(current_count - previous_count, 24));
                    valid_register <= '1';
                end if;
                first_window <= '0';
            else
                window_counter <= window_counter + 1;
            end if;
        end if;
    end process;
    mvid       <= mvid_register;
    mvid_valid <= valid_register;
end architecture;
