-- -----------------------------------------------------------------------------
-- video_out_4ppc
-- video_out_2ppc'nin saatte 4 piksel surumu. Microchip DisplayPort TX IP'sinin
-- native video girisi yalnizca 1 veya 4 piksel/saat kabul eder (g_IN_PIXEL_NUM),
-- 1280x1024@60 icin VCLK = 108 / 4 = 27 MHz (1080p60 icin 148.5 / 4 = 37.125 MHz).
-- Yatay degerler SAAT cinsindendir (1 saat = 4 piksel): 320/12/28/62 = 1688 piksel.
--
-- DP TX girisi:
--   dp_pixel_data(95:0) : 4 piksel x 24 bit (R=G=B gri). IP kurali: ILK piksel en
--                         anlamli grupta -> 95..72 = piksel 0, 23..0 = piksel 3.
--   dp_pixel_val(3:0)   : aktif bolgede (varsa siyah kenarlar dahil) '1111'.
--   dp_vsync            : dikey bosluk icinde, VS basinda 4 saatlik darbe (IP: 1-10 saat).
-- hsync/vsync/de ayrica cikar (hata ayiklama, baska ekran arayuzleri icin).
-- Kare kilidi (satir ekleme) video_out_2ppc ile aynidir.
-- FIFO kelimesi: sof & P3 & P2 & P1 & P0 (P0 = 7..0, soldaki piksel).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity video_out_4ppc is
    generic (
        H_ACT : natural := 480;  H_FP : natural := 22; H_SYNC : natural := 11; H_BP : natural := 37;
        V_ACT : natural := 1080; V_FP : natural := 4;  V_SYNC : natural := 5;  V_BP : natural := 36;
        HS_POL : std_logic := '1'; VS_POL : std_logic := '1';
        IMG_X : natural := 40;  IMG_W : natural := 400;     -- saat (4 piksel) cinsinden
        IMG_Y : natural := 0;   IMG_H : natural := 1080;
        START_LEVEL : natural := 16;
        HOLD_MAX    : natural := 8;
        VS_PULSE    : natural := 4;
        LVLW        : natural := 10
    );
    port (
        clk            : in  std_logic;
        rst            : in  std_logic;
        fifo_dout      : in  std_logic_vector(32 downto 0);
        fifo_empty     : in  std_logic;
        fifo_level     : in  unsigned(LVLW - 1 downto 0);
        fifo_rd        : out std_logic;
        hsync          : out std_logic;
        vsync          : out std_logic;
        de             : out std_logic;
        dp_pixel_data  : out std_logic_vector(95 downto 0);
        dp_pixel_val   : out std_logic_vector(3 downto 0);
        dp_vsync       : out std_logic;
        locked         : out std_logic;
        cnt_resync     : out unsigned(15 downto 0);
        cnt_underflow  : out unsigned(15 downto 0);
        cnt_hold_lines : out unsigned(15 downto 0)
    );
end entity;

architecture rtl of video_out_4ppc is
    constant H_TOT : natural := H_ACT + H_FP + H_SYNC + H_BP;
    constant V_TOT : natural := V_ACT + V_FP + V_SYNC + V_BP;
    signal hc    : natural range 0 to H_TOT - 1 := 0;
    signal vc    : natural range 0 to V_TOT - 1 := V_ACT;
    signal hold  : natural range 0 to V_TOT := 0;
    signal lck   : std_logic := '0';
    signal c_rs, c_uf, c_hold : unsigned(15 downto 0) := (others => '0');
    signal head_sof, ready, frame_end, in_img, consuming, discard : std_logic;

    function rgb(g : std_logic_vector(7 downto 0)) return std_logic_vector is
    begin
        return g & g & g;
    end function;
begin
    locked <= lck; cnt_resync <= c_rs; cnt_underflow <= c_uf; cnt_hold_lines <= c_hold;

    head_sof  <= (not fifo_empty) and fifo_dout(32);
    ready     <= '1' when head_sof = '1' and fifo_level >= START_LEVEL else '0';
    frame_end <= '1' when hc = H_TOT - 1 and vc = V_TOT - 1 else '0';
    in_img    <= '1' when lck = '1' and vc >= IMG_Y and vc < IMG_Y + IMG_H and hc >= IMG_X and hc < IMG_X + IMG_W else '0';
    consuming <= '1' when lck = '1' and vc < IMG_Y + IMG_H else '0';
    discard   <= (not consuming) and (not fifo_empty) and (not fifo_dout(32));
    fifo_rd   <= discard or (in_img and not fifo_empty);

    process(clk)
        variable hmax : natural;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                hc <= 0; vc <= V_ACT; hold <= 0;
                lck <= '0'; c_rs <= (others => '0'); c_uf <= (others => '0'); c_hold <= (others => '0');
                hsync <= not HS_POL; vsync <= not VS_POL; de <= '0';
                dp_pixel_data <= (others => '0'); dp_pixel_val <= "0000"; dp_vsync <= '0';
            else
                if lck = '0' and ready = '1' then
                    -- kilitsizken kamera karesi gelir gelmez dikey senkron satirina atla:
                    -- boylece once kare basi (vsync) darbesi cikar, ~41 satir sonra goruntu
                    -- baslar. Kare sonunu beklemek FIFO'yu tasirirdi.
                    hc <= 0; vc <= V_ACT + V_FP; hold <= 0; lck <= '1';
                elsif frame_end = '1' then
                    hc <= 0;
                    if lck = '1' then hmax := HOLD_MAX; else hmax := V_TOT; end if;
                    if ready = '1' then
                        vc <= 0; hold <= 0; lck <= '1';
                    elsif hold < hmax then
                        hold <= hold + 1;
                        c_hold <= c_hold + 1;
                    else
                        vc <= 0; hold <= 0;
                        if lck = '1' then c_rs <= c_rs + 1; end if;
                        lck <= '0';
                    end if;
                elsif hc = H_TOT - 1 then
                    hc <= 0; vc <= vc + 1;
                else
                    hc <= hc + 1;
                end if;

                if hc < H_ACT and vc < V_ACT then de <= '1'; dp_pixel_val <= "1111";
                else de <= '0'; dp_pixel_val <= "0000"; end if;
                if hc >= H_ACT + H_FP and hc < H_ACT + H_FP + H_SYNC then hsync <= HS_POL; else hsync <= not HS_POL; end if;
                if vc >= V_ACT + V_FP and vc < V_ACT + V_FP + V_SYNC then vsync <= VS_POL; else vsync <= not VS_POL; end if;
                if vc = V_ACT + V_FP and hc < VS_PULSE and hold = 0 then dp_vsync <= '1'; else dp_vsync <= '0'; end if;
                if in_img = '1' and fifo_empty = '0' then
                    dp_pixel_data <= rgb(fifo_dout(7 downto 0)) & rgb(fifo_dout(15 downto 8)) &
                                     rgb(fifo_dout(23 downto 16)) & rgb(fifo_dout(31 downto 24));
                else
                    dp_pixel_data <= (others => '0');
                    if in_img = '1' then c_uf <= c_uf + 1; end if;
                end if;
            end if;
        end if;
    end process;
end architecture;
