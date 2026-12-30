-- -----------------------------------------------------------------------------
-- ds100br111_driver
-- TI DS100BR111 redriver surucusu (DisplayPort hatlari). Register islemlerini
-- i2c_register_access uzerinden i2c_master'a gonderir.
-- Kaynak: TI DS100BR111 veri sayfasi, SMBus register haritasi.
--   ENSMB = 1 (SMBus modu), 7 bit adres AD0..AD3 pinleriyle secilir (kartta 0x5B).
--   Kanal A ve B = DisplayPort hat 0 ve 1 (ikisine ayni ayar yazilir).
--
-- Ust bloktan gelen komutlar:
--   enable = 0              : FSM bastan baslar (cipin reset pini yok)
--   command_configure darbe : asagidaki akis bir kez calisir
--
-- Akis (FSM):
--   STATE_IDLE -> STATE_STARTUP_WAIT -> STATE_READ_DEVICE_INFORMATION (0x51 = 0x67 mi?)
--   -> STATE_ENABLE_REGISTER_WRITES (0x06 = 0x18) -> STATE_WRITE_CONFIGURATION (6 register)
--   -> STATE_DONE
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ds100br111_driver is
    generic (
        CLK_HZ          : natural := 50_000_000;
        DEVICE_ADDRESS  : std_logic_vector(6 downto 0) := "1011011";   -- 0x5B
        STARTUP_WAIT_US : natural := 100;
        EQ_BOOST        : std_logic_vector(7 downto 0) := x"01";       -- giris esitleyici (kisa FPGA hatti: 0x00 ya da 0x01)
        DE_EMPHASIS     : std_logic_vector(2 downto 0) := "010";       -- cikis de-emphasis: 000 = 0 dB ... 010 = -3.5 dB ... 111 = -12 dB
        OUTPUT_SWING    : std_logic_vector(2 downto 0) := "011"        -- cikis genligi: 000 = 700 mVpp ... 011 = 1000 mVpp ... 110 = 1300 mVpp
    );
    port (
        clk                            : in  std_logic;
        reset                          : in  std_logic;
        -- ust bloktan komutlar
        enable                         : in  std_logic;
        command_configure              : in  std_logic;
        -- i2c_register_access arayuzu
        i2c_request_ready              : in  std_logic;
        i2c_request_valid              : out std_logic;
        i2c_request_read               : out std_logic;
        i2c_device_address             : out std_logic_vector(6 downto 0);
        i2c_register_address           : out std_logic_vector(15 downto 0);
        i2c_register_address_two_bytes : out std_logic;
        i2c_write_value                : out std_logic_vector(7 downto 0);
        i2c_request_done               : in  std_logic;
        i2c_read_value                 : in  std_logic_vector(7 downto 0);
        i2c_request_status             : in  std_logic_vector(1 downto 0);
        -- durum
        busy                           : out std_logic;
        done                           : out std_logic;
        i2c_error                      : out std_logic;
        first_error_status             : out std_logic_vector(1 downto 0);
        id_error                       : out std_logic;
        device_information             : out std_logic_vector(7 downto 0)   -- 0x51 okunan deger
    );
end entity;

architecture rtl of ds100br111_driver is
    -- register haritasi (veri sayfasi)
    constant REGISTER_SLAVE_CONTROL       : natural := 16#06#;   -- bit 3 = register yazmayi ac, bit 4 = 1 (ayrilmis)
    constant REGISTER_CHANNEL_A_EQ_BOOST  : natural := 16#0F#;
    constant REGISTER_CHANNEL_A_OUTPUT_MODE : natural := 16#10#; -- yazilmiyor (varsayilan 0xED)
    constant REGISTER_CHANNEL_A_DE_EMPHASIS : natural := 16#11#; -- 2:0 DEM (varsayilan 0x82)
    constant REGISTER_CHANNEL_B_EQ_BOOST  : natural := 16#16#;
    constant REGISTER_CHANNEL_B_OUTPUT_MODE : natural := 16#17#; -- yazilmiyor (varsayilan 0xED)
    constant REGISTER_CHANNEL_B_DE_EMPHASIS : natural := 16#18#; -- 2:0 DEM (varsayilan 0x82)
    constant REGISTER_CHANNEL_A_VOD       : natural := 16#23#;   -- 4:2 VOD (varsayilan 0x00)
    constant REGISTER_CHANNEL_B_VOD       : natural := 16#2D#;   -- 4:2 VOD (varsayilan 0xAD)
    constant REGISTER_DEVICE_INFORMATION  : natural := 16#51#;   -- 7:5 surum 011, 4:0 ID 00111 = 0x67

    constant EXPECTED_DEVICE_INFORMATION : std_logic_vector(7 downto 0) := x"67";
    constant SLAVE_CONTROL_VALUE         : std_logic_vector(7 downto 0) := x"18";   -- register yazma acik
    -- ayrilmis bitler varsayilan degerlerinde birakilir
    constant DE_EMPHASIS_VALUE   : std_logic_vector(7 downto 0) := "10000" & DE_EMPHASIS;
    constant CHANNEL_A_VOD_VALUE : std_logic_vector(7 downto 0) := "000" & OUTPUT_SWING & "00";
    constant CHANNEL_B_VOD_VALUE : std_logic_vector(7 downto 0) := "101" & OUTPUT_SWING & "01";

    type natural_array_type is array (natural range <>) of natural;
    type byte_array_type is array (natural range <>) of std_logic_vector(7 downto 0);
    constant CONFIGURATION_COUNT : natural := 6;
    constant CONFIGURATION_ADDRESS : natural_array_type(0 to CONFIGURATION_COUNT - 1) :=
        (REGISTER_CHANNEL_A_EQ_BOOST, REGISTER_CHANNEL_B_EQ_BOOST,
         REGISTER_CHANNEL_A_DE_EMPHASIS, REGISTER_CHANNEL_B_DE_EMPHASIS,
         REGISTER_CHANNEL_A_VOD, REGISTER_CHANNEL_B_VOD);
    constant CONFIGURATION_VALUE : byte_array_type(0 to CONFIGURATION_COUNT - 1) :=
        (EQ_BOOST, EQ_BOOST, DE_EMPHASIS_VALUE, DE_EMPHASIS_VALUE, CHANNEL_A_VOD_VALUE, CHANNEL_B_VOD_VALUE);

    constant STARTUP_WAIT_CLOCKS : natural := STARTUP_WAIT_US * (CLK_HZ / 1_000_000);

    type state_type is (
        STATE_IDLE,
        STATE_STARTUP_WAIT,
        STATE_READ_DEVICE_INFORMATION,
        STATE_ENABLE_REGISTER_WRITES,
        STATE_WRITE_CONFIGURATION,
        STATE_DONE
    );
    signal state                : state_type := STATE_IDLE;
    signal wait_counter         : natural range 0 to STARTUP_WAIT_CLOCKS := 0;
    signal list_index           : natural range 0 to CONFIGURATION_COUNT - 1 := 0;
    signal waiting_for_i2c      : std_logic := '0';
    signal i2c_error_register   : std_logic := '0';
    signal first_error_register : std_logic_vector(1 downto 0) := "00";
    signal id_error_register    : std_logic := '0';
    signal information_register : std_logic_vector(7 downto 0) := (others => '0');
begin
    i2c_error          <= i2c_error_register;
    first_error_status <= first_error_register;
    id_error           <= id_error_register;
    device_information <= information_register;
    busy               <= '1' when state /= STATE_IDLE and state /= STATE_DONE else '0';
    done               <= '1' when state = STATE_DONE else '0';
    i2c_device_address <= DEVICE_ADDRESS;
    i2c_register_address_two_bytes <= '0';

    process(clk)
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
                state                <= STATE_IDLE;
                waiting_for_i2c      <= '0';
                list_index           <= 0;
                i2c_error_register   <= '0';
                first_error_register <= "00";
                id_error_register    <= '0';
                information_register <= (others => '0');
                i2c_request_read     <= '0';
                i2c_register_address <= (others => '0');
                i2c_write_value      <= (others => '0');
            else
                if waiting_for_i2c = '1' and i2c_request_done = '1' and i2c_request_status /= "00" then
                    i2c_error_register <= '1';
                    if i2c_error_register = '0' then
                        first_error_register <= i2c_request_status;
                    end if;
                end if;

                case state is
                    when STATE_IDLE =>
                        if command_configure = '1' then
                            wait_counter <= STARTUP_WAIT_CLOCKS;
                            state        <= STATE_STARTUP_WAIT;
                        end if;

                    when STATE_STARTUP_WAIT =>
                        if wait_counter = 0 then
                            state <= STATE_READ_DEVICE_INFORMATION;
                        else
                            wait_counter <= wait_counter - 1;
                        end if;

                    when STATE_READ_DEVICE_INFORMATION =>
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('1', REGISTER_DEVICE_INFORMATION, x"00");
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c      <= '0';
                            information_register <= i2c_read_value;
                            if i2c_read_value /= EXPECTED_DEVICE_INFORMATION then
                                id_error_register <= '1';
                            end if;
                            state <= STATE_ENABLE_REGISTER_WRITES;
                        end if;

                    when STATE_ENABLE_REGISTER_WRITES =>
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('0', REGISTER_SLAVE_CONTROL, SLAVE_CONTROL_VALUE);
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c <= '0';
                            list_index      <= 0;
                            state           <= STATE_WRITE_CONFIGURATION;
                        end if;

                    when STATE_WRITE_CONFIGURATION =>
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('0', CONFIGURATION_ADDRESS(list_index), CONFIGURATION_VALUE(list_index));
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c <= '0';
                            if list_index = CONFIGURATION_COUNT - 1 then
                                state <= STATE_DONE;
                            else
                                list_index <= list_index + 1;
                            end if;
                        end if;

                    when STATE_DONE =>
                        null;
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
