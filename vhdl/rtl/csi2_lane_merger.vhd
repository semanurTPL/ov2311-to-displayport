-- -----------------------------------------------------------------------------
-- csi2_lane_merger (2 hat)
-- Iki hattin hizali baytlarini birlestirir. Hatlar arasinda birkac saatlik
-- kayma olabilecegi icin her hattin baytlari once kendi kucuk FIFO'suna yazilir;
-- iki FIFO'da da bayt varsa ikisi birlikte okunur:
--   merged_word = hat 1 bayti & hat 0 bayti   (hat 0 = cift sirali baytlar, hat 1 = tek)
-- Iki hattin da verisi bitince (HS sonu) FIFO'lar bosaltilir ve packet_end darbesi uretilir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_lane_merger is
    generic (
        FIFO_DEPTH_LOG2 : natural := 3     -- her hat icin 2^3 = 8 bayt
    );
    port (
        clk          : in  std_logic;
        reset        : in  std_logic;
        lane0_byte   : in  std_logic_vector(7 downto 0);
        lane0_valid  : in  std_logic;
        lane1_byte   : in  std_logic_vector(7 downto 0);
        lane1_valid  : in  std_logic;
        merged_word  : out std_logic_vector(15 downto 0);
        merged_valid : out std_logic;
        packet_end   : out std_logic;
        overflow     : out std_logic      -- darbe: hatlar arasi kayma FIFO derinligini asti
    );
end entity;

architecture rtl of csi2_lane_merger is
    constant FIFO_DEPTH : natural := 2 ** FIFO_DEPTH_LOG2;
    type byte_fifo_type is array (0 to FIFO_DEPTH - 1) of std_logic_vector(7 downto 0);
    signal lane0_fifo          : byte_fifo_type;
    signal lane1_fifo          : byte_fifo_type;
    signal lane0_write_pointer : unsigned(FIFO_DEPTH_LOG2 downto 0) := (others => '0');
    signal lane1_write_pointer : unsigned(FIFO_DEPTH_LOG2 downto 0) := (others => '0');
    signal read_pointer        : unsigned(FIFO_DEPTH_LOG2 downto 0) := (others => '0');
    signal any_lane_valid_previous : std_logic := '0';
    signal merged_word_register    : std_logic_vector(15 downto 0) := (others => '0');
begin
    merged_word <= merged_word_register;

    process(clk)
        variable any_lane_valid : std_logic;
        variable lane0_empty    : boolean;
        variable lane1_empty    : boolean;
        variable read_index     : natural range 0 to FIFO_DEPTH - 1;
    begin
        if rising_edge(clk) then
            any_lane_valid := lane0_valid or lane1_valid;
            lane0_empty    := lane0_write_pointer = read_pointer;
            lane1_empty    := lane1_write_pointer = read_pointer;
            read_index     := to_integer(read_pointer(FIFO_DEPTH_LOG2 - 1 downto 0));
            merged_valid   <= '0';
            packet_end     <= '0';
            overflow       <= '0';
            any_lane_valid_previous <= any_lane_valid;

            if reset = '1' then
                lane0_write_pointer     <= (others => '0');
                lane1_write_pointer     <= (others => '0');
                read_pointer            <= (others => '0');
                any_lane_valid_previous <= '0';

            elsif any_lane_valid = '0' and any_lane_valid_previous = '1' then
                -- iki hattin da verisi bitti: paket sonu, FIFO'lari bosalt
                lane0_write_pointer <= (others => '0');
                lane1_write_pointer <= (others => '0');
                read_pointer        <= (others => '0');
                packet_end          <= '1';

            else
                if lane0_valid = '1' then
                    lane0_fifo(to_integer(lane0_write_pointer(FIFO_DEPTH_LOG2 - 1 downto 0))) <= lane0_byte;
                    lane0_write_pointer <= lane0_write_pointer + 1;
                end if;
                if lane1_valid = '1' then
                    lane1_fifo(to_integer(lane1_write_pointer(FIFO_DEPTH_LOG2 - 1 downto 0))) <= lane1_byte;
                    lane1_write_pointer <= lane1_write_pointer + 1;
                end if;
                if (lane0_write_pointer - read_pointer) = FIFO_DEPTH or
                   (lane1_write_pointer - read_pointer) = FIFO_DEPTH then
                    overflow <= '1';
                end if;
                if not lane0_empty and not lane1_empty then
                    merged_word_register <= lane1_fifo(read_index) & lane0_fifo(read_index);
                    merged_valid         <= '1';
                    read_pointer         <= read_pointer + 1;
                end if;
            end if;
        end if;
    end process;
end architecture;
