-- -----------------------------------------------------------------------------
-- csi2_byte_aligner
-- PF_IOD_GENERIC_RX'ten gelen hizasiz 8 bitlik kelimelerde D-PHY senkron baytini
-- (0xB8; hatta zaman sirasiyla 0,0,0,1,1,1,0,1) arar, bulunan bit kaymasini
-- paket sonuna kadar sabit tutar ve hizali bayt uretir.
-- Varsayim: unaligned_byte(0) zamanca ilk gelen bit. Degilse BIT_REVERSE = true.
--
-- Akis (FSM), hat HS'e her girdiginde bastan:
--   STATE_SETTLE       : ilk SETTLE_WORDS kelime yok sayilir (D-PHY THS-SETTLE)
--   STATE_SEARCH_SYNC  : 0xB8 aranir; hemen oncesindeki 8 bit de 0 olmali (HS-zero),
--                        boylece rastgele eslesme elenir. Arama icin sure siniri yok.
--   STATE_LOCKED       : bulunan bit kaymasiyla hizali bayt cikar
--   Hat LP'ye donunce STATE_SETTLE'a donulur; senkron bulunamadiysa sync_error darbesi.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_byte_aligner is
    generic (
        BIT_REVERSE  : boolean := false;
        SETTLE_WORDS : natural := 5
    );
    port (
        clk            : in  std_logic;
        reset          : in  std_logic;
        hs_active      : in  std_logic;
        unaligned_byte : in  std_logic_vector(7 downto 0);
        aligned_byte   : out std_logic_vector(7 downto 0);
        aligned_valid  : out std_logic;
        sync_found     : out std_logic;   -- darbe
        sync_error     : out std_logic    -- darbe: hat LP-11'e dondu ama senkron bulunamadi
    );
end entity;

architecture rtl of csi2_byte_aligner is
    type state_type is (STATE_SETTLE, STATE_SEARCH_SYNC, STATE_LOCKED);

    -- hat LP'deyken FSM'in bekledigi durum
    function idle_state return state_type is
    begin
        if SETTLE_WORDS = 0 then
            return STATE_SEARCH_SYNC;
        else
            return STATE_SETTLE;
        end if;
    end function;

    signal state                : state_type := idle_state;
    signal current_byte         : std_logic_vector(7 downto 0) := (others => '0');   -- bit sirasi duzeltilmis
    signal previous_byte        : std_logic_vector(7 downto 0) := (others => '0');
    signal older_byte           : std_logic_vector(7 downto 0) := (others => '0');
    signal two_byte_window      : std_logic_vector(15 downto 0);
    signal bit_offset           : natural range 0 to 7 := 0;
    signal settle_counter       : natural range 0 to SETTLE_WORDS := 0;
    signal hs_active_previous   : std_logic := '0';
    signal sync_pattern_seen    : std_logic;
    signal sync_pattern_offset  : natural range 0 to 7;
    signal aligned_byte_register : std_logic_vector(7 downto 0) := (others => '0');
begin
    reverse_bits : if BIT_REVERSE generate
        bit_loop : for bit_number in 0 to 7 generate
            current_byte(bit_number) <= unaligned_byte(7 - bit_number);
        end generate;
    end generate;
    keep_bits : if not BIT_REVERSE generate
        current_byte <= unaligned_byte;
    end generate;

    aligned_byte    <= aligned_byte_register;
    two_byte_window <= current_byte & previous_byte;   -- alt bitler zamanca once geldi

    -- 0xB8 ve oncesinde 8 sifir bit (24 bitlik pencerede 8 olasi kayma)
    sync_search : process(two_byte_window, older_byte)
        variable three_byte_window : std_logic_vector(23 downto 0);
    begin
        three_byte_window   := two_byte_window & older_byte;
        sync_pattern_seen   <= '0';
        sync_pattern_offset <= 0;
        for offset in 7 downto 0 loop
            if three_byte_window(offset + 15 downto offset) = x"B800" then
                sync_pattern_seen   <= '1';
                sync_pattern_offset <= offset;
            end if;
        end loop;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            previous_byte      <= current_byte;
            older_byte         <= previous_byte;
            hs_active_previous <= hs_active;
            sync_found         <= '0';
            sync_error         <= '0';
            aligned_valid      <= '0';
            if reset = '1' or hs_active = '0' then
                if reset = '0' and hs_active_previous = '1' and state /= STATE_LOCKED then
                    sync_error <= '1';
                end if;
                state          <= idle_state;
                settle_counter <= 0;
            else
                case state is
                    when STATE_SETTLE =>
                        if settle_counter = SETTLE_WORDS - 1 then
                            state <= STATE_SEARCH_SYNC;
                        end if;
                        settle_counter <= settle_counter + 1;

                    when STATE_SEARCH_SYNC =>
                        if sync_pattern_seen = '1' then
                            bit_offset <= sync_pattern_offset;
                            sync_found <= '1';
                            state      <= STATE_LOCKED;
                        end if;

                    when STATE_LOCKED =>
                        aligned_byte_register <= two_byte_window(bit_offset + 7 downto bit_offset);
                        aligned_valid         <= '1';
                end case;
            end if;
        end if;
    end process;
end architecture;
