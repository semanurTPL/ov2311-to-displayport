-- -----------------------------------------------------------------------------
-- video_out_4ppc
-- Ekran video zamanlama ureteci + satir FIFO'su okuyucu + gri -> RGB.
-- Saatte 4 piksel: Microchip DisplayPort TX IP'sinin native video girisi 1 ya da
-- 4 piksel/saat kabul eder. 1280x1024@60 icin piksel saati 108 / 4 = 27 MHz.
-- Yatay degerler SAAT cinsindendir (1 saat = 4 piksel): 320/12/28/62 = 1688 piksel.
--
-- DP TX girisi:
--   dp_pixel_data(95:0) : 4 piksel x 24 bit (R = G = B gri). IP kurali: ILK piksel en
--                         anlamli grupta -> 95..72 = piksel 0, 23..0 = piksel 3.
--   dp_pixel_valid(3:0) : aktif bolgede "1111".
--   dp_vsync_pulse      : dikey bosluk icinde, VS basinda VSYNC_PULSE_CLOCKS saatlik darbe.
-- hsync / vsync / data_enable ayrica cikar.
-- FIFO kelimesi: kare_basi & P3 & P2 & P1 & P0 (P0 = 7..0, soldaki piksel).
--
-- Kare kilidi (FSM):
--   STATE_UNLOCKED : FIFO'nun basinda kare basi isaretli grup ve en az START_LEVEL
--                    kelime gorulunce dogrudan dikey senkron satirina atlanir ->
--                    STATE_LOCKED. (Kare sonunu beklemek FIFO'yu tasirirdi.)
--   STATE_LOCKED   : her kare sonunda yeni kamera karesi hazirsa yeni kare baslar;
--                    degilse son satir tekrarlanir (en fazla HOLD_MAX_LINES satir).
--                    Kamera karesi ekrandan biraz uzun (OV2311 VTS = 1476) oldugu
--                    icin her karede 0 ya da 1 satir eklenir. Gelmezse STATE_UNLOCKED.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity video_out_4ppc is
    generic (
        H_ACTIVE : natural := 320;  H_FRONT_PORCH : natural := 12; H_SYNC : natural := 28; H_BACK_PORCH : natural := 62;
        V_ACTIVE : natural := 1024; V_FRONT_PORCH : natural := 1;  V_SYNC : natural := 3;  V_BACK_PORCH : natural := 38;
        HSYNC_POLARITY : std_logic := '1';
        VSYNC_POLARITY : std_logic := '1';
        IMAGE_X      : natural := 0;    IMAGE_WIDTH  : natural := 320;   -- saat (4 piksel) cinsinden
        IMAGE_Y      : natural := 0;    IMAGE_HEIGHT : natural := 1024;
        START_LEVEL        : natural := 16;
        HOLD_MAX_LINES     : natural := 8;
        VSYNC_PULSE_CLOCKS : natural := 4;
        LEVEL_WIDTH        : natural := 10
    );
    port (
        clk              : in  std_logic;
        reset            : in  std_logic;
        fifo_read_data   : in  std_logic_vector(32 downto 0);
        fifo_empty       : in  std_logic;
        fifo_level       : in  unsigned(LEVEL_WIDTH - 1 downto 0);
        fifo_read_enable : out std_logic;
        hsync            : out std_logic;
        vsync            : out std_logic;
        data_enable      : out std_logic;
        dp_pixel_data    : out std_logic_vector(95 downto 0);
        dp_pixel_valid   : out std_logic_vector(3 downto 0);
        dp_vsync_pulse   : out std_logic;
        locked           : out std_logic;
        count_resync     : out unsigned(15 downto 0);   -- kilit kac kez kaybedildi
        count_underflow  : out unsigned(15 downto 0);   -- goruntu alaninda FIFO bostu
        count_hold_lines : out unsigned(15 downto 0)    -- eklenen bekleme satiri
    );
end entity;

architecture rtl of video_out_4ppc is
    constant H_TOTAL : natural := H_ACTIVE + H_FRONT_PORCH + H_SYNC + H_BACK_PORCH;
    constant V_TOTAL : natural := V_ACTIVE + V_FRONT_PORCH + V_SYNC + V_BACK_PORCH;
    constant V_SYNC_START : natural := V_ACTIVE + V_FRONT_PORCH;
    constant H_SYNC_START : natural := H_ACTIVE + H_FRONT_PORCH;

    type lock_state_type is (STATE_UNLOCKED, STATE_LOCKED);
    signal lock_state         : lock_state_type := STATE_UNLOCKED;
    signal column_counter     : natural range 0 to H_TOTAL - 1 := 0;          -- saat cinsinden
    signal line_counter       : natural range 0 to V_TOTAL - 1 := V_ACTIVE;
    signal hold_line_counter  : natural range 0 to V_TOTAL := 0;
    signal resync_counter     : unsigned(15 downto 0) := (others => '0');
    signal underflow_counter  : unsigned(15 downto 0) := (others => '0');
    signal hold_lines_counter : unsigned(15 downto 0) := (others => '0');

    signal is_locked            : std_logic;
    signal fifo_head_is_frame_start : std_logic;
    signal camera_frame_ready   : std_logic;   -- FIFO'da yeni kare hazir
    signal last_clock_of_frame  : std_logic;
    signal last_clock_of_line   : std_logic;
    signal inside_image         : std_logic;
    signal image_lines_ahead    : std_logic;   -- bu karede hala goruntu satiri okunacak
    signal discard_word         : std_logic;   -- kare disinda kalan eski veri atilir

    function gray_to_rgb(gray : std_logic_vector(7 downto 0)) return std_logic_vector is
    begin
        return gray & gray & gray;
    end function;
begin
    is_locked        <= '1' when lock_state = STATE_LOCKED else '0';
    locked           <= is_locked;
    count_resync     <= resync_counter;
    count_underflow  <= underflow_counter;
    count_hold_lines <= hold_lines_counter;

    fifo_head_is_frame_start <= (not fifo_empty) and fifo_read_data(32);
    camera_frame_ready  <= '1' when fifo_head_is_frame_start = '1' and fifo_level >= START_LEVEL else '0';
    last_clock_of_line  <= '1' when column_counter = H_TOTAL - 1 else '0';
    last_clock_of_frame <= '1' when column_counter = H_TOTAL - 1 and line_counter = V_TOTAL - 1 else '0';
    inside_image        <= '1' when is_locked = '1' and line_counter >= IMAGE_Y and line_counter < IMAGE_Y + IMAGE_HEIGHT
                                    and column_counter >= IMAGE_X and column_counter < IMAGE_X + IMAGE_WIDTH else '0';
    image_lines_ahead   <= '1' when is_locked = '1' and line_counter < IMAGE_Y + IMAGE_HEIGHT else '0';
    discard_word        <= (not image_lines_ahead) and (not fifo_empty) and (not fifo_read_data(32));
    fifo_read_enable    <= discard_word or (inside_image and not fifo_empty);

    process(clk)
    begin
        if rising_edge(clk) then
            if reset = '1' then
                lock_state         <= STATE_UNLOCKED;
                column_counter     <= 0;
                line_counter       <= V_ACTIVE;
                hold_line_counter  <= 0;
                resync_counter     <= (others => '0');
                underflow_counter  <= (others => '0');
                hold_lines_counter <= (others => '0');
                hsync          <= not HSYNC_POLARITY;
                vsync          <= not VSYNC_POLARITY;
                data_enable    <= '0';
                dp_pixel_data  <= (others => '0');
                dp_pixel_valid <= "0000";
                dp_vsync_pulse <= '0';
            else
                ------------------------------------------- sayaclar ve kilit FSM'i
                case lock_state is
                    when STATE_UNLOCKED =>
                        if camera_frame_ready = '1' then
                            -- kamera karesi geldi: dikey senkron satirina atla, once vsync cikar
                            column_counter    <= 0;
                            line_counter      <= V_SYNC_START;
                            hold_line_counter <= 0;
                            lock_state        <= STATE_LOCKED;
                        elsif last_clock_of_frame = '1' then
                            column_counter <= 0;
                            if hold_line_counter < V_TOTAL then
                                hold_line_counter  <= hold_line_counter + 1;
                                hold_lines_counter <= hold_lines_counter + 1;
                            else
                                line_counter      <= 0;
                                hold_line_counter <= 0;
                            end if;
                        elsif last_clock_of_line = '1' then
                            column_counter <= 0;
                            line_counter   <= line_counter + 1;
                        else
                            column_counter <= column_counter + 1;
                        end if;

                    when STATE_LOCKED =>
                        if last_clock_of_frame = '1' then
                            column_counter <= 0;
                            if camera_frame_ready = '1' then          -- yeni kare
                                line_counter      <= 0;
                                hold_line_counter <= 0;
                            elsif hold_line_counter < HOLD_MAX_LINES then  -- son satiri tekrarla
                                hold_line_counter  <= hold_line_counter + 1;
                                hold_lines_counter <= hold_lines_counter + 1;
                            else                                      -- kamera gelmedi: kilit kaybi
                                line_counter      <= 0;
                                hold_line_counter <= 0;
                                resync_counter    <= resync_counter + 1;
                                lock_state        <= STATE_UNLOCKED;
                            end if;
                        elsif last_clock_of_line = '1' then
                            column_counter <= 0;
                            line_counter   <= line_counter + 1;
                        else
                            column_counter <= column_counter + 1;
                        end if;
                end case;

                ------------------------------------------- senkron ve piksel cikislari
                if column_counter < H_ACTIVE and line_counter < V_ACTIVE then
                    data_enable    <= '1';
                    dp_pixel_valid <= "1111";
                else
                    data_enable    <= '0';
                    dp_pixel_valid <= "0000";
                end if;
                if column_counter >= H_SYNC_START and column_counter < H_SYNC_START + H_SYNC then
                    hsync <= HSYNC_POLARITY;
                else
                    hsync <= not HSYNC_POLARITY;
                end if;
                if line_counter >= V_SYNC_START and line_counter < V_SYNC_START + V_SYNC then
                    vsync <= VSYNC_POLARITY;
                else
                    vsync <= not VSYNC_POLARITY;
                end if;
                if line_counter = V_SYNC_START and column_counter < VSYNC_PULSE_CLOCKS and hold_line_counter = 0 then
                    dp_vsync_pulse <= '1';
                else
                    dp_vsync_pulse <= '0';
                end if;
                if inside_image = '1' and fifo_empty = '0' then
                    dp_pixel_data <= gray_to_rgb(fifo_read_data(7 downto 0))   & gray_to_rgb(fifo_read_data(15 downto 8)) &
                                     gray_to_rgb(fifo_read_data(23 downto 16)) & gray_to_rgb(fifo_read_data(31 downto 24));
                else
                    dp_pixel_data <= (others => '0');
                    if inside_image = '1' then
                        underflow_counter <= underflow_counter + 1;
                    end if;
                end if;
            end if;
        end if;
    end process;
end architecture;
