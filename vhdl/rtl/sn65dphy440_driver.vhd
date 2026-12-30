-- -----------------------------------------------------------------------------
-- sn65dphy440_driver
-- TI SN65DPHY440SS MIPI D-PHY retimer surucusu. Register islemlerini
-- i2c_register_access uzerinden i2c_master'a gonderir.
-- Kaynak: TI SN65DPHY440SS veri sayfasi (SLLSEO9D), bolum 6.5 register haritasi.
--   I2C adresi fabrikada 1101100 (0x6C), en fazla 100 kHz.
--   RSTN = 1 iken I2C calisir, RSTN = 0 butun register'lari varsayilana dondurur.
--   RSTN acik-drenaj surulur (veri sayfasi), bu yuzden retimer_reset_n = 0 ya da 1
--   ust blokta '0' ya da 'Z' yapilir.
--
-- Ust bloktan gelen komutlar:
--   enable = 0              : retimer resette tutulur, FSM bastan baslar
--   command_configure darbe : RSTN birakilir ve asagidaki akis bir kez calisir
--
-- Akis (FSM):
--   STATE_HOLD_RESET -> STATE_WAIT_AFTER_RESET -> STATE_READ_DEVICE_ID (8 bayt)
--   -> STATE_READ_DEVICE_REVISION -> STATE_WRITE_CONFIGURATION (4 register)
--   -> STATE_VERIFY_RX_EQUALIZER (0x09 geri okunur) -> STATE_DONE
--   Cip cevap vermese (NACK) de akis sonuna kadar gider ve done verir; hat kilitliyse
--   (zaman asimi) akis hemen STATE_DONE'a gecer; hatalar
--   i2c_error / first_error_status / id_error / verify_error bayraklarinda kalir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sn65dphy440_driver is
    generic (
        CLK_HZ                 : natural := 50_000_000;
        DEVICE_ADDRESS         : std_logic_vector(6 downto 0) := "1101100";   -- 0x6C
        RESET_RELEASE_WAIT_US  : natural := 1000;
        -- 0x09 RX esitleyici: 00 = 0 dB, 01 = 2.5 dB, 11 = 5 dB
        RX_EQ_CLOCK_LANE       : std_logic_vector(1 downto 0) := "01";
        RX_EQ_DATA_LANES       : std_logic_vector(1 downto 0) := "01";
        -- 0x0A LP kenar hizi (70 pF'ta): 00 = 18 ns, 01 = 21 ns, 10 = 15 ns, 11 = 27 ns
        LP_TX_DA_EDGE_RATE     : std_logic_vector(1 downto 0) := "00";
        LP_TX_DB_EDGE_RATE     : std_logic_vector(1 downto 0) := "00";
        -- HS kenar hizi (1 Gbps'te): 00 = 200 ps, 01 = 150 ps, 10 = 250 ps, 11 = 300 ps
        HS_CLOCK_EDGE_RATE     : std_logic_vector(1 downto 0) := "00";   -- 0x0A
        HS_DATA_EDGE_RATE      : std_logic_vector(1 downto 0) := "00";   -- 0x0B, dort veri hattina ayni
        -- 0x0E HS cikis: genlik 00 = 180 mV, 01 = 200 mV, 1X = 220 mV; on vurgu 00 = 1.5 dB, 01 = 0 dB, 1X = 2.5 dB
        HS_TX_SWING            : std_logic_vector(1 downto 0) := "01";
        HS_TX_PRE_EMPHASIS     : std_logic_vector(1 downto 0) := "00"
    );
    port (
        clk                    : in  std_logic;
        reset                  : in  std_logic;
        -- ust bloktan komutlar
        enable                 : in  std_logic;
        command_configure      : in  std_logic;
        -- retimer pini
        retimer_reset_n        : out std_logic;   -- 0 = RSTN'i asagi cek, 1 = birak
        -- i2c_register_access arayuzu
        i2c_request_ready      : in  std_logic;
        i2c_request_valid      : out std_logic;
        i2c_request_read       : out std_logic;
        i2c_device_address     : out std_logic_vector(6 downto 0);
        i2c_register_address   : out std_logic_vector(15 downto 0);
        i2c_register_address_two_bytes : out std_logic;
        i2c_write_value        : out std_logic_vector(7 downto 0);
        i2c_request_done       : in  std_logic;
        i2c_read_value         : in  std_logic_vector(7 downto 0);
        i2c_request_status     : in  std_logic_vector(1 downto 0);   -- "00" tamam, "01" NACK, "10" zaman asimi, "11" hat kilitli
        -- durum
        busy                   : out std_logic;
        done                   : out std_logic;
        i2c_error              : out std_logic;                      -- en az bir I2C islemi basarisiz
        first_error_status     : out std_logic_vector(1 downto 0);   -- ilk basarisiz islemin durum kodu
        id_error               : out std_logic;
        verify_error           : out std_logic;
        device_revision        : out std_logic_vector(7 downto 0)
    );
end entity;

architecture rtl of sn65dphy440_driver is
    -- register haritasi (veri sayfasi bolum 6.5)
    constant REGISTER_DEVICE_ID_FIRST     : natural := 16#00#;   -- 0x00..0x07 "DPHY100 " (R)
    constant REGISTER_DEVICE_REVISION     : natural := 16#08#;   -- (R)
    constant REGISTER_RX_EQUALIZER        : natural := 16#09#;   -- 3:2 RXEQ_CLK, 1:0 RXEQ_DATA (RW)
    constant REGISTER_LP_HS_EDGE_RATE     : natural := 16#0A#;   -- 7:6 LPTXDA_ERC, 5:4 LPTXDB_ERC, 1:0 HSC_ERC (RW)
    constant REGISTER_HS_DATA_EDGE_RATE   : natural := 16#0B#;   -- 7:6 DB3, 5:4 DB2, 3:2 DB1, 1:0 DB0 (RW)
    constant REGISTER_CONTENTION_STATUS   : natural := 16#0D#;   -- 5 CDB0N, 4 CDB0P, 1 CDA0N, 0 CDA0P (R)
    constant REGISTER_HS_TX_CONTROL       : natural := 16#0E#;   -- 5:4 HSTX_VSADJ, 1:0 HSTX_PRE (RWU)
    constant REGISTER_BTA_TIMEOUT_LOW     : natural := 16#10#;   -- BTA zaman asimi alt bayt (RW, varsayilan 0xFF)
    constant REGISTER_BTA_TIMEOUT_HIGH    : natural := 16#11#;   -- BTA zaman asimi ust bayt (RW, varsayilan 0xFF)

    -- DEVICE_ID: veri sayfasi Tablo 6-6 "Addresses 0x07 - 0x00 = {0x20,0x30,0x30,0x31,0x59,0x48,0x50,0x44}"
    -- yani 0x00 = 'D' ... 0x07 = ' '. Kartta okunarak dogrulandi (2026-12-29).
    type byte_array_type is array (natural range <>) of std_logic_vector(7 downto 0);
    constant EXPECTED_DEVICE_ID : byte_array_type(0 to 7) :=
        (x"44", x"50", x"48", x"59", x"31", x"30", x"30", x"20");   -- "DPHY100 "

    -- yazilacak register'lar (sirayla)
    constant RX_EQUALIZER_VALUE      : std_logic_vector(7 downto 0) := "0000" & RX_EQ_CLOCK_LANE & RX_EQ_DATA_LANES;
    constant LP_HS_EDGE_RATE_VALUE   : std_logic_vector(7 downto 0) := LP_TX_DA_EDGE_RATE & LP_TX_DB_EDGE_RATE & "00" & HS_CLOCK_EDGE_RATE;
    constant HS_DATA_EDGE_RATE_VALUE : std_logic_vector(7 downto 0) := HS_DATA_EDGE_RATE & HS_DATA_EDGE_RATE & HS_DATA_EDGE_RATE & HS_DATA_EDGE_RATE;
    constant HS_TX_CONTROL_VALUE     : std_logic_vector(7 downto 0) := "00" & HS_TX_SWING & "00" & HS_TX_PRE_EMPHASIS;

    type natural_array_type is array (natural range <>) of natural;
    constant CONFIGURATION_COUNT : natural := 4;
    constant CONFIGURATION_ADDRESS : natural_array_type(0 to CONFIGURATION_COUNT - 1) :=
        (REGISTER_RX_EQUALIZER, REGISTER_LP_HS_EDGE_RATE, REGISTER_HS_DATA_EDGE_RATE, REGISTER_HS_TX_CONTROL);
    constant CONFIGURATION_VALUE : byte_array_type(0 to CONFIGURATION_COUNT - 1) :=
        (RX_EQUALIZER_VALUE, LP_HS_EDGE_RATE_VALUE, HS_DATA_EDGE_RATE_VALUE, HS_TX_CONTROL_VALUE);

    constant RESET_WAIT_CLOCKS : natural := RESET_RELEASE_WAIT_US * (CLK_HZ / 1_000_000);

    type state_type is (
        STATE_HOLD_RESET,
        STATE_WAIT_AFTER_RESET,
        STATE_READ_DEVICE_ID,
        STATE_READ_DEVICE_REVISION,
        STATE_WRITE_CONFIGURATION,
        STATE_VERIFY_RX_EQUALIZER,
        STATE_DONE
    );
    signal state              : state_type := STATE_HOLD_RESET;
    signal wait_counter       : natural range 0 to RESET_WAIT_CLOCKS := 0;
    signal list_index         : natural range 0 to 7 := 0;
    signal waiting_for_i2c    : std_logic := '0';
    signal reset_n_register   : std_logic := '0';
    signal i2c_error_register : std_logic := '0';
    signal first_error_register : std_logic_vector(1 downto 0) := "00";
    signal id_error_register  : std_logic := '0';
    signal verify_register    : std_logic := '0';
    signal revision_register  : std_logic_vector(7 downto 0) := (others => '0');
begin
    retimer_reset_n      <= reset_n_register;
    i2c_error            <= i2c_error_register;
    first_error_status   <= first_error_register;
    id_error             <= id_error_register;
    verify_error         <= verify_register;
    device_revision      <= revision_register;
    busy                 <= '1' when state /= STATE_HOLD_RESET and state /= STATE_DONE else '0';
    done                 <= '1' when state = STATE_DONE else '0';
    i2c_device_address   <= DEVICE_ADDRESS;
    i2c_register_address_two_bytes <= '0';              -- 8 bit register adresi

    process(clk)
        -- i2c_register_access'e bir register islemi ver
        procedure send_i2c_request(read_not_write : in std_logic;
                                   register_index : in natural;
                                   data_value     : in std_logic_vector(7 downto 0)) is
        begin
            i2c_request_valid    <= '1';
            i2c_request_read     <= read_not_write;
            i2c_register_address <= std_logic_vector(to_unsigned(register_index, 16));
            i2c_write_value      <= data_value;
            waiting_for_i2c      <= '1';
        end procedure;
    begin
        if rising_edge(clk) then
            i2c_request_valid <= '0';
            if reset = '1' or enable = '0' then
                state             <= STATE_HOLD_RESET;
                reset_n_register  <= '0';
                waiting_for_i2c   <= '0';
                list_index        <= 0;
                i2c_error_register   <= '0';
                first_error_register <= "00";
                id_error_register <= '0';
                verify_register   <= '0';
                revision_register <= (others => '0');
                i2c_request_read     <= '0';
                i2c_register_address <= (others => '0');
                i2c_write_value      <= (others => '0');
            else
                -- her islem sonunda cevap kontrolu
                if waiting_for_i2c = '1' and i2c_request_done = '1' and i2c_request_status /= "00" then
                    i2c_error_register <= '1';
                    if i2c_error_register = '0' then
                        first_error_register <= i2c_request_status;
                    end if;
                end if;

                case state is
                    when STATE_HOLD_RESET =>
                        if command_configure = '1' then
                            reset_n_register <= '1';
                            wait_counter     <= RESET_WAIT_CLOCKS;
                            state            <= STATE_WAIT_AFTER_RESET;
                        end if;

                    when STATE_WAIT_AFTER_RESET =>
                        if wait_counter = 0 then
                            list_index <= 0;
                            state      <= STATE_READ_DEVICE_ID;
                        else
                            wait_counter <= wait_counter - 1;
                        end if;

                    when STATE_READ_DEVICE_ID =>
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('1', REGISTER_DEVICE_ID_FIRST + list_index, x"00");
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c <= '0';
                            if i2c_read_value /= EXPECTED_DEVICE_ID(list_index) then
                                id_error_register <= '1';
                            end if;
                            if list_index = 7 then
                                state <= STATE_READ_DEVICE_REVISION;
                            else
                                list_index <= list_index + 1;
                            end if;
                        end if;

                    when STATE_READ_DEVICE_REVISION =>
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('1', REGISTER_DEVICE_REVISION, x"00");
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c   <= '0';
                            revision_register <= i2c_read_value;
                            list_index        <= 0;
                            state             <= STATE_WRITE_CONFIGURATION;
                        end if;

                    when STATE_WRITE_CONFIGURATION =>
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('0', CONFIGURATION_ADDRESS(list_index), CONFIGURATION_VALUE(list_index));
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c <= '0';
                            if list_index = CONFIGURATION_COUNT - 1 then
                                state <= STATE_VERIFY_RX_EQUALIZER;
                            else
                                list_index <= list_index + 1;
                            end if;
                        end if;

                    when STATE_VERIFY_RX_EQUALIZER =>     -- yazma gercekten tuttu mu?
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('1', REGISTER_RX_EQUALIZER, x"00");
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c <= '0';
                            -- yalniz basarili okumada degeri karsilastir (NACK'te zaten i2c_error var)
                            if i2c_request_status = "00" and i2c_read_value /= RX_EQUALIZER_VALUE then
                                verify_register <= '1';
                            end if;
                            state <= STATE_DONE;
                        end if;

                    when STATE_DONE =>
                        null;                             -- enable = 0 olana kadar burada kalir
                end case;

                -- hat kilitli ya da zaman asimi ("10"/"11"): kalan islemler de basarisiz
                -- olacagi icin liste birakilir, hata kodu first_error_status'ta kalir
                if waiting_for_i2c = '1' and i2c_request_done = '1' and i2c_request_status(1) = '1' then
                    waiting_for_i2c <= '0';
                    state           <= STATE_DONE;
                end if;
            end if;
        end if;
    end process;
end architecture;
