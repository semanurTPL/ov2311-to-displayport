-- -----------------------------------------------------------------------------
-- raw10_unpacker
-- CSI-2 RAW10 verisini piksele cevirir: her 5 bayt = 4 piksel.
--   bayt 0..3 = P0..P3'un ust 8 biti, bayt 4 = P3[1:0] P2[1:0] P1[1:0] P0[1:0]
-- Giris saatte 2 bayt, cikis saatte en fazla 1 grup (4 piksel).
--   pixels_8bit : ust 8 bitler (P0 = 7..0)
--   pixels_10bit: tam 10 bit    (P0 = 9..0)
-- Calisma: gelen baytlar byte_buffer'da birikir; 5 bayt olunca bir grup cikar,
-- kalan baytlar bir sonraki gruba devreder.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity raw10_unpacker is
    port (
        clk            : in  std_logic;
        reset          : in  std_logic;
        payload_word   : in  std_logic_vector(15 downto 0);
        payload_valid  : in  std_logic;
        line_start     : in  std_logic;
        line_end       : in  std_logic;
        frame_start_in : in  std_logic;
        pixels_8bit    : out std_logic_vector(31 downto 0);
        pixels_10bit   : out std_logic_vector(39 downto 0);
        pixels_valid   : out std_logic;
        start_of_line  : out std_logic;
        end_of_line    : out std_logic;
        frame_start    : out std_logic    -- frame_start_in'in 1 saat gecikmis hali
    );
end entity;

architecture rtl of raw10_unpacker is
    signal byte_buffer            : std_logic_vector(55 downto 0) := (others => '0');   -- en fazla 7 bayt
    signal bytes_in_buffer        : natural range 0 to 7 := 0;
    signal start_of_line_pending  : std_logic := '0';
    signal pixels_8bit_register   : std_logic_vector(31 downto 0) := (others => '0');
    signal pixels_10bit_register  : std_logic_vector(39 downto 0) := (others => '0');
begin
    pixels_8bit  <= pixels_8bit_register;
    pixels_10bit <= pixels_10bit_register;

    process(clk)
        variable buffer_next : std_logic_vector(55 downto 0);
        variable count_next  : natural range 0 to 7;
        variable group_bytes : std_logic_vector(39 downto 0);   -- tamamlanan 5 bayt
        variable group_ready : boolean;
    begin
        if rising_edge(clk) then
            pixels_valid  <= '0';
            start_of_line <= '0';
            end_of_line   <= '0';
            frame_start   <= frame_start_in;
            if reset = '1' then
                bytes_in_buffer       <= 0;
                byte_buffer           <= (others => '0');
                start_of_line_pending <= '0';
            elsif payload_valid = '1' then
                -- satir basinda tampon bosaltilir
                if line_start = '1' then
                    buffer_next := (others => '0');
                    count_next  := 0;
                else
                    buffer_next := byte_buffer;
                    count_next  := bytes_in_buffer;
                end if;
                -- yeni 2 bayti ekle (count_next <= 4 oldugundan 55'i gecmez)
                buffer_next(count_next * 8 + 15 downto count_next * 8) := payload_word;
                count_next  := count_next + 2;
                group_ready := count_next >= 5;
                group_bytes := buffer_next(39 downto 0);
                if group_ready then
                    buffer_next := x"0000000000" & buffer_next(55 downto 40);
                    count_next  := count_next - 5;
                end if;
                byte_buffer     <= buffer_next;
                bytes_in_buffer <= count_next;

                if line_start = '1' then
                    start_of_line_pending <= '1';
                end if;
                if group_ready then
                    pixels_valid         <= '1';
                    pixels_8bit_register <= group_bytes(31 downto 0);
                    for pixel_number in 0 to 3 loop
                        pixels_10bit_register(pixel_number * 10 + 9 downto pixel_number * 10) <=
                            group_bytes(pixel_number * 8 + 7 downto pixel_number * 8) &
                            group_bytes(32 + pixel_number * 2 + 1 downto 32 + pixel_number * 2);
                    end loop;
                    start_of_line         <= line_start or start_of_line_pending;
                    start_of_line_pending <= '0';
                    end_of_line           <= line_end;
                end if;
            end if;
        end if;
    end process;
end architecture;
