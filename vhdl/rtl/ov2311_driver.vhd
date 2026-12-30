-- -----------------------------------------------------------------------------
-- ov2311_driver
-- OmniVision OV2311 sensor surucusu. Register islemlerini i2c_register_access
-- uzerinden i2c_master'a gonderir (SCCB = I2C uyumlu, 16 bit register adresi).
-- Register listesi ov2311_init_rom'da (Raspberry Pi Linux surucusu ov2311.c).
--
-- Ust bloktan gelen komutlar:
--   enable = 0              : sensor kapali (XSHUTDOWN = 0), FSM bastan baslar
--   command_configure darbe : XSHUTDOWN birakilir ve asagidaki akis bir kez calisir
--
-- Akis (FSM):
--   STATE_SHUTDOWN -> STATE_POWER_UP_WAIT (POWER_UP_WAIT_MS)
--   -> STATE_FETCH_ENTRY: ROM'daki siradaki satirin tipine gore
--        tip 0 yaz   -> STATE_WRITE_REGISTER
--        tip 1 bekle -> STATE_DELAY (veri = ms)
--        tip 2 oku   -> STATE_READ_CHIP_ID (beklenen degerle karsilastir)
--        tip 3 son   -> STATE_DONE
--   Cip cevap vermese (NACK) de liste sonuna kadar gider ve done verir; hat kilitliyse
--   (zaman asimi) hemen STATE_DONE'a gecer.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ov2311_driver is
    generic (
        CLK_HZ            : natural := 50_000_000;
        DEVICE_ADDRESS    : std_logic_vector(6 downto 0) := "1100000";   -- 0x60 (yazma 0xC0, okuma 0xC1)
        POWER_UP_WAIT_MS  : natural := 10;
        TEST_PATTERN      : boolean := false   -- true: sensor kendi test desenini gonderir (0x5E00 = 0x80)
    );
    port (
        clk                            : in  std_logic;
        reset                          : in  std_logic;
        -- ust bloktan komutlar
        enable                         : in  std_logic;
        command_configure              : in  std_logic;
        -- sensor pini
        sensor_shutdown_n              : out std_logic;   -- OV2311 XSHUTDOWN (0 = kapali)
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
        i2c_error                      : out std_logic;   -- en az bir I2C islemi basarisiz
        first_error_status             : out std_logic_vector(1 downto 0);
        id_error                       : out std_logic;   -- chip ID 0x2311 degil
        chip_id                        : out std_logic_vector(15 downto 0)
    );
end entity;

architecture rtl of ov2311_driver is
    -- ROM satir tipleri (ov2311_init_rom)
    constant ENTRY_WRITE    : std_logic_vector(1 downto 0) := "00";
    constant ENTRY_DELAY_MS : std_logic_vector(1 downto 0) := "01";
    constant ENTRY_CHECK    : std_logic_vector(1 downto 0) := "10";
    constant ENTRY_END      : std_logic_vector(1 downto 0) := "11";

    -- ozel register'lar
    constant REGISTER_CHIP_ID_HIGH  : std_logic_vector(15 downto 0) := x"300A";   -- 0x23
    constant REGISTER_CHIP_ID_LOW   : std_logic_vector(15 downto 0) := x"300B";   -- 0x11
    constant REGISTER_TEST_PATTERN  : std_logic_vector(15 downto 0) := x"5E00";   -- 0x80 = test deseni acik
    constant REGISTER_MODE_SELECT   : std_logic_vector(15 downto 0) := x"0100";   -- 1 = goruntu akisi (listenin son satiri)

    constant CLOCKS_PER_MS : natural := CLK_HZ / 1000;

    type state_type is (
        STATE_SHUTDOWN,
        STATE_POWER_UP_WAIT,
        STATE_FETCH_ENTRY,
        STATE_WRITE_REGISTER,
        STATE_READ_CHIP_ID,
        STATE_DELAY,
        STATE_DONE
    );
    signal state            : state_type := STATE_SHUTDOWN;
    signal wait_counter     : natural := 0;
    signal entry_index      : unsigned(7 downto 0) := (others => '0');
    signal entry_word       : std_logic_vector(25 downto 0);
    signal entry_type       : std_logic_vector(1 downto 0);
    signal entry_address    : std_logic_vector(15 downto 0);
    signal entry_data       : std_logic_vector(7 downto 0);
    signal entry_write_data : std_logic_vector(7 downto 0);
    signal waiting_for_i2c  : std_logic := '0';
    signal shutdown_n_register   : std_logic := '0';
    signal i2c_error_register    : std_logic := '0';
    signal first_error_register  : std_logic_vector(1 downto 0) := "00";
    signal id_error_register     : std_logic := '0';
    signal chip_id_register      : std_logic_vector(15 downto 0) := (others => '0');
begin
    -- register listesi
    register_list : entity work.ov2311_init_rom
        port map (entry_index => entry_index, entry_word => entry_word);
    entry_type    <= entry_word(25 downto 24);
    entry_address <= entry_word(23 downto 8);
    entry_data    <= entry_word(7 downto 0);
    entry_write_data <= x"80" when TEST_PATTERN and entry_address = REGISTER_TEST_PATTERN else entry_data;

    sensor_shutdown_n  <= shutdown_n_register;
    i2c_error          <= i2c_error_register;
    first_error_status <= first_error_register;
    id_error           <= id_error_register;
    chip_id            <= chip_id_register;
    busy               <= '1' when state /= STATE_SHUTDOWN and state /= STATE_DONE else '0';
    done               <= '1' when state = STATE_DONE else '0';
    i2c_device_address <= DEVICE_ADDRESS;
    i2c_register_address_two_bytes <= '1';    -- OV2311: 16 bit register adresi

    process(clk)
        -- i2c_register_access'e bir register islemi ver
        procedure send_i2c_request(read_not_write : in std_logic;
                                   address_value  : in std_logic_vector(15 downto 0);
                                   data_value     : in std_logic_vector(7 downto 0)) is
        begin
            i2c_request_valid    <= '1';
            i2c_request_read     <= read_not_write;
            i2c_register_address <= address_value;
            i2c_write_value      <= data_value;
            waiting_for_i2c      <= '1';
        end procedure;
    begin
        if rising_edge(clk) then
            i2c_request_valid <= '0';
            if reset = '1' or enable = '0' then
                state                <= STATE_SHUTDOWN;
                shutdown_n_register  <= '0';
                waiting_for_i2c      <= '0';
                entry_index          <= (others => '0');
                i2c_error_register   <= '0';
                first_error_register <= "00";
                id_error_register    <= '0';
                chip_id_register     <= (others => '0');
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
                    when STATE_SHUTDOWN =>
                        if command_configure = '1' then
                            shutdown_n_register <= '1';
                            wait_counter        <= POWER_UP_WAIT_MS * CLOCKS_PER_MS;
                            state               <= STATE_POWER_UP_WAIT;
                        end if;

                    when STATE_POWER_UP_WAIT =>
                        if wait_counter = 0 then
                            entry_index <= (others => '0');
                            state       <= STATE_FETCH_ENTRY;
                        else
                            wait_counter <= wait_counter - 1;
                        end if;

                    when STATE_FETCH_ENTRY =>
                        if entry_type = ENTRY_END then
                            state <= STATE_DONE;
                        elsif entry_type = ENTRY_DELAY_MS then
                            wait_counter <= to_integer(unsigned(entry_data)) * CLOCKS_PER_MS;
                            state        <= STATE_DELAY;
                        elsif entry_type = ENTRY_CHECK then
                            state <= STATE_READ_CHIP_ID;
                        else
                            state <= STATE_WRITE_REGISTER;
                        end if;

                    when STATE_WRITE_REGISTER =>
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('0', entry_address, entry_write_data);
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c <= '0';
                            entry_index     <= entry_index + 1;
                            state           <= STATE_FETCH_ENTRY;
                        end if;

                    when STATE_READ_CHIP_ID =>
                        if waiting_for_i2c = '0' then
                            if i2c_request_ready = '1' then
                                send_i2c_request('1', entry_address, x"00");
                            end if;
                        elsif i2c_request_done = '1' then
                            waiting_for_i2c <= '0';
                            if i2c_read_value /= entry_data then
                                id_error_register <= '1';
                            end if;
                            if entry_address = REGISTER_CHIP_ID_HIGH then
                                chip_id_register(15 downto 8) <= i2c_read_value;
                            elsif entry_address = REGISTER_CHIP_ID_LOW then
                                chip_id_register(7 downto 0) <= i2c_read_value;
                            end if;
                            entry_index <= entry_index + 1;
                            state       <= STATE_FETCH_ENTRY;
                        end if;

                    when STATE_DELAY =>
                        if wait_counter = 0 then
                            entry_index <= entry_index + 1;
                            state       <= STATE_FETCH_ENTRY;
                        else
                            wait_counter <= wait_counter - 1;
                        end if;

                    when STATE_DONE =>
                        null;                               -- enable = 0 olana kadar burada kalir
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
