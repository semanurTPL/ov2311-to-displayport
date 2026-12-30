-- -----------------------------------------------------------------------------
-- csi2_packet_decoder (2 hat, saatte 16 bit)
-- Hat birlestiriciden gelen kelimelerden CSI-2 paketlerini cikarir.
--   Baslik (2 kelime): DI, WC dusuk, WC yuksek, ECC -> ECC kontrol / duzeltme
--   Kisa paket (DT <= 0x0F): Frame Start / Frame End (VIRTUAL_CHANNEL icin)
--   Uzun paket: WC bayt veri (DATA_TYPE ve VIRTUAL_CHANNEL eslesirse disari verilir),
--               ardindan 2 bayt CRC kontrolu
-- Kisit: WC cift olmali (OV2311 RAW10 satiri = 2000 bayt). Tek WC'li paket atlanir.
--
-- Akis (FSM), her paket icin:
--   STATE_HEADER_FIRST_WORD -> STATE_HEADER_SECOND_WORD -> (uzun paket) STATE_PAYLOAD
--   -> STATE_CRC -> STATE_WAIT_PACKET_END ; packet_end gelince basa
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_packet_decoder is
    generic (
        DATA_TYPE       : std_logic_vector(5 downto 0) := "101011";   -- 0x2B RAW10
        VIRTUAL_CHANNEL : std_logic_vector(1 downto 0) := "00"
    );
    port (
        clk                     : in  std_logic;
        reset                   : in  std_logic;
        merged_word             : in  std_logic_vector(15 downto 0);
        merged_valid            : in  std_logic;
        packet_end              : in  std_logic;
        frame_start             : out std_logic;
        frame_end               : out std_logic;
        frame_number            : out std_logic_vector(15 downto 0);
        line_start              : out std_logic;
        line_end                : out std_logic;
        payload_word            : out std_logic_vector(15 downto 0);   -- (7 downto 0) = ilk bayt
        payload_valid           : out std_logic;
        count_ecc_corrected     : out unsigned(15 downto 0);
        count_ecc_uncorrectable : out unsigned(15 downto 0);
        count_crc_error         : out unsigned(15 downto 0);
        count_odd_word_count    : out unsigned(15 downto 0);
        last_word_count         : out std_logic_vector(15 downto 0);
        last_data_identifier    : out std_logic_vector(7 downto 0)
    );
end entity;

architecture rtl of csi2_packet_decoder is
    -- CRC-16 (polinom 0x1021, yansitilmis 0x8408, baslangic 0xFFFF), once en dusuk bit
    function crc16_add_byte(crc_value : std_logic_vector(15 downto 0);
                            data_byte : std_logic_vector(7 downto 0)) return std_logic_vector is
        variable crc_next : std_logic_vector(15 downto 0) := crc_value;
        variable feedback : std_logic;
    begin
        for bit_number in 0 to 7 loop
            feedback := data_byte(bit_number) xor crc_next(0);
            crc_next := '0' & crc_next(15 downto 1);
            if feedback = '1' then
                crc_next := crc_next xor x"8408";
            end if;
        end loop;
        return crc_next;
    end function;

    constant DATA_TYPE_FRAME_START : std_logic_vector(5 downto 0) := "000000";
    constant DATA_TYPE_FRAME_END   : std_logic_vector(5 downto 0) := "000001";

    type state_type is (
        STATE_HEADER_FIRST_WORD,
        STATE_HEADER_SECOND_WORD,
        STATE_PAYLOAD,
        STATE_CRC,
        STATE_WAIT_PACKET_END
    );
    signal state                    : state_type := STATE_HEADER_FIRST_WORD;
    signal saved_data_identifier    : std_logic_vector(7 downto 0) := (others => '0');
    signal saved_word_count_low     : std_logic_vector(7 downto 0) := (others => '0');
    signal bytes_remaining          : unsigned(15 downto 0) := (others => '0');
    signal pass_payload             : std_logic := '0';   -- bu paketin verisi disari verilecek
    signal first_payload_word       : std_logic := '0';
    signal running_crc              : std_logic_vector(15 downto 0) := (others => '1');
    signal header_raw               : std_logic_vector(23 downto 0);
    signal header_corrected         : std_logic_vector(23 downto 0);
    signal header_ecc_corrected     : std_logic;
    signal header_ecc_uncorrectable : std_logic;
    signal ecc_corrected_counter     : unsigned(15 downto 0) := (others => '0');
    signal ecc_uncorrectable_counter : unsigned(15 downto 0) := (others => '0');
    signal crc_error_counter         : unsigned(15 downto 0) := (others => '0');
    signal odd_word_count_counter    : unsigned(15 downto 0) := (others => '0');
    signal payload_word_register     : std_logic_vector(15 downto 0) := (others => '0');
begin
    -- ikinci baslik kelimesi geldigi anda: {WC yuksek, WC dusuk, DI}, ECC = merged_word(15:8)
    header_raw <= merged_word(7 downto 0) & saved_word_count_low & saved_data_identifier;
    header_check : entity work.csi2_ecc
        port map (header_in => header_raw, ecc_in => merged_word(15 downto 8), header_out => header_corrected,
                  corrected => header_ecc_corrected, uncorrectable => header_ecc_uncorrectable);

    payload_word            <= payload_word_register;
    count_ecc_corrected     <= ecc_corrected_counter;
    count_ecc_uncorrectable <= ecc_uncorrectable_counter;
    count_crc_error         <= crc_error_counter;
    count_odd_word_count    <= odd_word_count_counter;

    process(clk)
        variable data_identifier : std_logic_vector(7 downto 0);
        variable word_count      : std_logic_vector(15 downto 0);
        variable packet_type     : std_logic_vector(5 downto 0);
        variable packet_channel  : std_logic_vector(1 downto 0);
    begin
        if rising_edge(clk) then
            data_identifier := header_corrected(7 downto 0);
            word_count      := header_corrected(23 downto 8);
            packet_type     := data_identifier(5 downto 0);
            packet_channel  := data_identifier(7 downto 6);
            frame_start   <= '0';
            frame_end     <= '0';
            line_start    <= '0';
            line_end      <= '0';
            payload_valid <= '0';
            if reset = '1' then
                state                     <= STATE_HEADER_FIRST_WORD;
                ecc_corrected_counter     <= (others => '0');
                ecc_uncorrectable_counter <= (others => '0');
                crc_error_counter         <= (others => '0');
                odd_word_count_counter    <= (others => '0');
                last_word_count           <= (others => '0');
                last_data_identifier      <= (others => '0');
                frame_number              <= (others => '0');
            elsif packet_end = '1' then
                state <= STATE_HEADER_FIRST_WORD;
            elsif merged_valid = '1' then
                case state is
                    when STATE_HEADER_FIRST_WORD =>
                        saved_data_identifier <= merged_word(7 downto 0);
                        saved_word_count_low  <= merged_word(15 downto 8);
                        state                 <= STATE_HEADER_SECOND_WORD;

                    when STATE_HEADER_SECOND_WORD =>
                        if header_ecc_corrected = '1' then
                            ecc_corrected_counter <= ecc_corrected_counter + 1;
                        end if;
                        if header_ecc_uncorrectable = '1' then
                            ecc_uncorrectable_counter <= ecc_uncorrectable_counter + 1;
                            state <= STATE_WAIT_PACKET_END;            -- basliga guvenilmez: paketi at
                        else
                            last_word_count      <= word_count;
                            last_data_identifier <= data_identifier;
                            if unsigned(packet_type) <= 15 then        -- kisa paket
                                if packet_channel = VIRTUAL_CHANNEL then
                                    if packet_type = DATA_TYPE_FRAME_START then
                                        frame_start  <= '1';
                                        frame_number <= word_count;
                                    end if;
                                    if packet_type = DATA_TYPE_FRAME_END then
                                        frame_end <= '1';
                                    end if;
                                end if;
                                state <= STATE_WAIT_PACKET_END;
                            elsif word_count(0) = '1' then             -- tek WC desteklenmiyor
                                odd_word_count_counter <= odd_word_count_counter + 1;
                                state <= STATE_WAIT_PACKET_END;
                            elsif unsigned(word_count) = 0 then
                                running_crc <= x"FFFF";
                                state       <= STATE_CRC;
                            else
                                bytes_remaining <= unsigned(word_count);
                                if packet_type = DATA_TYPE and packet_channel = VIRTUAL_CHANNEL then
                                    pass_payload <= '1';
                                else
                                    pass_payload <= '0';
                                end if;
                                first_payload_word <= '1';
                                running_crc        <= x"FFFF";
                                state              <= STATE_PAYLOAD;
                            end if;
                        end if;

                    when STATE_PAYLOAD =>
                        running_crc        <= crc16_add_byte(crc16_add_byte(running_crc, merged_word(7 downto 0)), merged_word(15 downto 8));
                        bytes_remaining    <= bytes_remaining - 2;
                        first_payload_word <= '0';
                        if pass_payload = '1' then
                            payload_word_register <= merged_word;
                            payload_valid         <= '1';
                            line_start            <= first_payload_word;
                            if bytes_remaining = 2 then
                                line_end <= '1';
                            end if;
                        end if;
                        if bytes_remaining = 2 then
                            state <= STATE_CRC;
                        end if;

                    when STATE_CRC =>
                        if merged_word /= running_crc then
                            crc_error_counter <= crc_error_counter + 1;
                        end if;
                        state <= STATE_WAIT_PACKET_END;

                    when STATE_WAIT_PACKET_END =>
                        null;                                          -- packet_end bekle
                end case;
            end if;
        end if;
    end process;
end architecture;
