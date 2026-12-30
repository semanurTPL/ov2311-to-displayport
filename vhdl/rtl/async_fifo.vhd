-- -----------------------------------------------------------------------------
-- async_fifo (sentezlenebilir, gray kodlu isaretciler, first-word-fall-through)
-- MIPI bayt saati alanindan piksel saati alanina gecis ve satir tamponu.
--   read_data, empty = 0 iken gecerlidir; read_enable ile bir sonrakine gecilir.
-- Bellek saatli okumali basit cift portlu RAM olarak yazildi; Synplify bunu
-- dogrudan LSRAM'e yerlestirir (IP gerekmez). ADDRESS_WIDTH = 17 icin
-- 131072 x 33 bit = ~264 LSRAM (MPF100T: 352).
-- Isaretciler diger saat alanina gray kodla gecer (her adimda tek bit degisir).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity async_fifo is
    generic (
        DATA_WIDTH    : natural := 33;
        ADDRESS_WIDTH : natural := 9          -- derinlik = 2^ADDRESS_WIDTH
    );
    port (
        write_clock  : in  std_logic;
        write_reset  : in  std_logic;
        write_enable : in  std_logic;
        write_data   : in  std_logic_vector(DATA_WIDTH - 1 downto 0);
        full         : out std_logic;
        overflow     : out std_logic;     -- kalici: dolu iken yazma denendi
        read_clock   : in  std_logic;
        read_reset   : in  std_logic;
        read_enable  : in  std_logic;
        read_data    : out std_logic_vector(DATA_WIDTH - 1 downto 0);
        empty        : out std_logic;
        read_level   : out unsigned(ADDRESS_WIDTH downto 0)
    );
end entity;

architecture rtl of async_fifo is
    constant DEPTH : natural := 2 ** ADDRESS_WIDTH;
    type memory_type is array (0 to DEPTH - 1) of std_logic_vector(DATA_WIDTH - 1 downto 0);
    signal memory : memory_type;

    function binary_to_gray(binary : unsigned) return unsigned is
    begin
        return binary xor shift_right(binary, 1);
    end function;
    function gray_to_binary(gray : unsigned) return unsigned is
        variable binary : unsigned(gray'range);
    begin
        binary(gray'high) := gray(gray'high);
        for bit_number in gray'high - 1 downto gray'low loop
            binary(bit_number) := binary(bit_number + 1) xor gray(bit_number);
        end loop;
        return binary;
    end function;

    -- yazma tarafi
    signal write_pointer_binary      : unsigned(ADDRESS_WIDTH downto 0) := (others => '0');
    signal write_pointer_gray        : unsigned(ADDRESS_WIDTH downto 0) := (others => '0');
    signal read_pointer_gray_sync1   : unsigned(ADDRESS_WIDTH downto 0) := (others => '0');
    signal read_pointer_gray_sync2   : unsigned(ADDRESS_WIDTH downto 0) := (others => '0');
    signal read_pointer_in_write_domain : unsigned(ADDRESS_WIDTH downto 0);
    signal full_internal             : std_logic;
    signal overflow_register         : std_logic := '0';
    -- okuma tarafi
    signal read_pointer_binary       : unsigned(ADDRESS_WIDTH downto 0) := (others => '0');
    signal read_pointer_gray         : unsigned(ADDRESS_WIDTH downto 0) := (others => '0');
    signal write_pointer_gray_sync1  : unsigned(ADDRESS_WIDTH downto 0) := (others => '0');
    signal write_pointer_gray_sync2  : unsigned(ADDRESS_WIDTH downto 0) := (others => '0');
    signal write_pointer_in_read_domain : unsigned(ADDRESS_WIDTH downto 0);
    signal memory_empty              : std_logic;
    signal memory_output             : std_logic_vector(DATA_WIDTH - 1 downto 0);
    signal output_valid              : std_logic := '0';   -- memory_output'ta okunmamis veri var
    signal fetch_next_word           : std_logic;
begin
    ---------------------------------------------------------------- yazma ----
    read_pointer_in_write_domain <= gray_to_binary(read_pointer_gray_sync2);
    full_internal <= '1' when (write_pointer_binary - read_pointer_in_write_domain) = DEPTH else '0';
    full          <= full_internal;
    overflow      <= overflow_register;

    write_process : process(write_clock)
    begin
        if rising_edge(write_clock) then
            if write_reset = '1' then
                write_pointer_binary    <= (others => '0');
                write_pointer_gray      <= (others => '0');
                read_pointer_gray_sync1 <= (others => '0');
                read_pointer_gray_sync2 <= (others => '0');
                overflow_register       <= '0';
            else
                read_pointer_gray_sync1 <= read_pointer_gray;
                read_pointer_gray_sync2 <= read_pointer_gray_sync1;
                if write_enable = '1' then
                    if full_internal = '1' then
                        overflow_register <= '1';
                    else
                        memory(to_integer(write_pointer_binary(ADDRESS_WIDTH - 1 downto 0))) <= write_data;
                        write_pointer_binary <= write_pointer_binary + 1;
                        write_pointer_gray   <= binary_to_gray(write_pointer_binary + 1);
                    end if;
                end if;
            end if;
        end if;
    end process;

    ---------------------------------------------------------------- okuma ----
    write_pointer_in_read_domain <= gray_to_binary(write_pointer_gray_sync2);
    memory_empty    <= '1' when write_pointer_in_read_domain = read_pointer_binary else '0';
    -- cikis bossa ya da bu saatte okunuyorsa bir sonraki kelimeyi bellekten cek
    fetch_next_word <= '1' when memory_empty = '0' and (output_valid = '0' or read_enable = '1') else '0';
    empty      <= not output_valid;
    read_data  <= memory_output;
    read_level <= write_pointer_in_read_domain - read_pointer_binary + 1 when output_valid = '1'
                  else write_pointer_in_read_domain - read_pointer_binary;

    read_process : process(read_clock)
    begin
        if rising_edge(read_clock) then
            if fetch_next_word = '1' then
                memory_output <= memory(to_integer(read_pointer_binary(ADDRESS_WIDTH - 1 downto 0)));   -- saatli okuma (LSRAM)
            end if;
            if read_reset = '1' then
                read_pointer_binary      <= (others => '0');
                read_pointer_gray        <= (others => '0');
                write_pointer_gray_sync1 <= (others => '0');
                write_pointer_gray_sync2 <= (others => '0');
                output_valid             <= '0';
            else
                write_pointer_gray_sync1 <= write_pointer_gray;
                write_pointer_gray_sync2 <= write_pointer_gray_sync1;
                if fetch_next_word = '1' then
                    read_pointer_binary <= read_pointer_binary + 1;
                    read_pointer_gray   <= binary_to_gray(read_pointer_binary + 1);
                    output_valid        <= '1';
                elsif read_enable = '1' then
                    output_valid <= '0';
                end if;
            end if;
        end if;
    end process;
end architecture;
