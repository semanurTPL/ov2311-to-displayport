-- -----------------------------------------------------------------------------
-- video_out_2ppc
-- Cikis video zamanlama ureteci + satir FIFO'su okuyucu + gri -> RGB.
-- Saatte 2 piksel: even_pix (0,2,4..) ve odd_pix (1,3,5..), her biri 24 bit
-- R = G = B = 8 bit gri. Varsayilan: 1920x1080@60, saat 74.25 MHz.
-- Yatay degerler SAAT cinsindendir (1 saat = 2 piksel).
-- Satir sirasi: vc = 0 .. V_ACT-1 aktif, sonra on bosluk, sync, arka bosluk.
--
-- Kare kilidi (satir ekleyerek): her karenin sonunda FIFO'nun basinda kare-basi
-- (sof) isaretli grup ve en az START_LEVEL kelime yoksa bir bos satir daha
-- eklenir. Kamera karesi ekrandan biraz uzun tutulursa (OV2311 VTS = 1476) her
-- karede 0 ya da 1 satir eklenir; satir uzunlugu ve hsync degismez.
-- Kilitliyken en fazla HOLD_MAX satir beklenir; kilitsizken kamera karesi gelir gelmez baslanir.
-- FIFO kelimesi: sof & P3 & P2 & P1 & P0 (P0 = 7..0).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity video_out_2ppc is
    generic (
        H_ACT : natural := 960;  H_FP : natural := 44; H_SYNC : natural := 22; H_BP : natural := 74;
        V_ACT : natural := 1080; V_FP : natural := 4;  V_SYNC : natural := 5;  V_BP : natural := 36;
        HS_POL : std_logic := '1'; VS_POL : std_logic := '1';
        IMG_X : natural := 80;  IMG_W : natural := 800;
        IMG_Y : natural := 0;   IMG_H : natural := 1080;
        START_LEVEL : natural := 16;
        HOLD_MAX    : natural := 8;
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
        even_pix       : out std_logic_vector(23 downto 0);
        odd_pix        : out std_logic_vector(23 downto 0);
        locked         : out std_logic;
        cnt_resync     : out unsigned(15 downto 0);
        cnt_underflow  : out unsigned(15 downto 0);
        cnt_hold_lines : out unsigned(15 downto 0)
    );
end entity;

architecture rtl of video_out_2ppc is
    constant H_TOT : natural := H_ACT + H_FP + H_SYNC + H_BP;
    constant V_TOT : natural := V_ACT + V_FP + V_SYNC + V_BP;
    signal hc    : natural range 0 to H_TOT - 1 := 0;
    signal vc    : natural range 0 to V_TOT - 1 := V_ACT;
    signal hold  : natural range 0 to V_TOT := 0;
    signal phase : std_logic := '0';
    signal lck   : std_logic := '0';
    signal c_rs, c_uf, c_hold : unsigned(15 downto 0) := (others => '0');
    signal head_sof, ready, frame_end, in_img, consuming, discard : std_logic;
begin
    locked <= lck; cnt_resync <= c_rs; cnt_underflow <= c_uf; cnt_hold_lines <= c_hold;

    head_sof  <= (not fifo_empty) and fifo_dout(32);
    ready     <= '1' when head_sof = '1' and fifo_level >= START_LEVEL else '0';
    frame_end <= '1' when hc = H_TOT - 1 and vc = V_TOT - 1 else '0';
    in_img    <= '1' when lck = '1' and vc >= IMG_Y and vc < IMG_Y + IMG_H and hc >= IMG_X and hc < IMG_X + IMG_W else '0';
    consuming <= '1' when lck = '1' and vc < IMG_Y + IMG_H else '0';
    discard   <= (not consuming) and (not fifo_empty) and (not fifo_dout(32));
    fifo_rd   <= discard or (in_img and phase and not fifo_empty);

    process(clk)
        variable hmax : natural;
    begin
        if rising_edge(clk) then
            if rst = '1' then
                hc <= 0; vc <= V_ACT; hold <= 0; phase <= '0';
                lck <= '0'; c_rs <= (others => '0'); c_uf <= (others => '0'); c_hold <= (others => '0');
                hsync <= not HS_POL; vsync <= not VS_POL; de <= '0';
                even_pix <= (others => '0'); odd_pix <= (others => '0');
            else
                -- sayaclar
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
                        hold <= hold + 1;                 -- ayni bos satiri tekrarla
                        c_hold <= c_hold + 1;
                    else
                        vc <= 0; hold <= 0;               -- bekleme bitti: siyah kare
                        if lck = '1' then c_rs <= c_rs + 1; end if;
                        lck <= '0';
                    end if;
                elsif hc = H_TOT - 1 then
                    hc <= 0; vc <= vc + 1;
                else
                    hc <= hc + 1;
                end if;
                if in_img = '1' then phase <= not phase; else phase <= '0'; end if;

                -- cikislar (1 saat gecikmeli, birbiriyle tutarli)
                if hc < H_ACT and vc < V_ACT then de <= '1'; else de <= '0'; end if;
                if hc >= H_ACT + H_FP and hc < H_ACT + H_FP + H_SYNC then hsync <= HS_POL; else hsync <= not HS_POL; end if;
                if vc >= V_ACT + V_FP and vc < V_ACT + V_FP + V_SYNC then vsync <= VS_POL; else vsync <= not VS_POL; end if;
                if in_img = '1' and fifo_empty = '0' then
                    if phase = '1' then
                        even_pix <= fifo_dout(23 downto 16) & fifo_dout(23 downto 16) & fifo_dout(23 downto 16);
                        odd_pix  <= fifo_dout(31 downto 24) & fifo_dout(31 downto 24) & fifo_dout(31 downto 24);
                    else
                        even_pix <= fifo_dout(7 downto 0) & fifo_dout(7 downto 0) & fifo_dout(7 downto 0);
                        odd_pix  <= fifo_dout(15 downto 8) & fifo_dout(15 downto 8) & fifo_dout(15 downto 8);
                    end if;
                else
                    even_pix <= (others => '0');
                    odd_pix  <= (others => '0');
                    if in_img = '1' then c_uf <= c_uf + 1; end if;
                end if;
            end if;
        end if;
    end process;
end architecture;
