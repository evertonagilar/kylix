%% Code that Kylix does not write: float registers, more than 16 at once, and 300 of the others. The .beam next to
%% this file is what the erlc of OTP 29 makes of it, with +deterministic +no_line_info, and what kylix_vm_test loads.
-module(kylix_off). -export([floats/1, many/1]).
floats(X) when is_number(X) -> F = X * 1.0, {-(F * 3.0 + 1.0) / F, F, -F, sum(F)}.
sum(F) when is_float(F) -> F1 = F + 1.0, F2 = F + 2.0, F3 = F + 3.0, F4 = F + 4.0, F5 = F + 5.0, F6 = F + 6.0, F7 = F + 7.0, F8 = F + 8.0, F9 = F +
    9.0, F10 = F + 10.0, F11 = F + 11.0, F12 = F + 12.0, F13 = F + 13.0, F14 = F + 14.0, F15 = F + 15.0, F16 = F + 16.0, F17 = F + 17.0, F18 = F +
    18.0, F19 = F + 19.0, F20 = F + 20.0, F21 = F + 21.0, F22 = F + 22.0, F23 = F + 23.0, F24 = F + 24.0, F25 = F + 25.0, F26 = F + 26.0, F27 = F +
    27.0, F28 = F + 28.0, F29 = F + 29.0, F30 = F + 30.0, F30 * F30 - F29 * F29 - F28 * F28 - F27 * F27 - F26 * F26 - F25 * F25 - F24 * F24 - F23 *
    F23 - F22 * F22 - F21 * F21 - F20 * F20 - F19 * F19 - F18 * F18 - F17 * F17 - F16 * F16 - F15 * F15 - F14 * F14 - F13 * F13 - F12 * F12 - F11 *
    F11 - F10 * F10 - F9 * F9 - F8 * F8 - F7 * F7 - F6 * F6 - F5 * F5 - F4 * F4 - F3 * F3 - F2 * F2 - F1 * F1 + F1 + F2 + F3 + F4 + F5 + F6 + F7 + F8
    + F9 + F10 + F11 + F12 + F13 + F14 + F15 + F16 + F17 + F18 + F19 + F20 + F21 + F22 + F23 + F24 + F25 + F26 + F27 + F28 + F29 + F30.
many(T) -> A1 = element(1, T) + 1, A2 = element(2, T) + 1, A3 = element(3, T) + 1, A4 = element(4, T) + 1, A5 = element(5, T) + 1, A6 = element(6, T)
    + 1, A7 = element(7, T) + 1, A8 = element(8, T) + 1, A9 = element(9, T) + 1, A10 = element(10, T) + 1, A11 = element(11, T) + 1, A12 = element(12,
    T) + 1, A13 = element(13, T) + 1, A14 = element(14, T) + 1, A15 = element(15, T) + 1, A16 = element(16, T) + 1, A17 = element(17, T) + 1, A18 =
    element(18, T) + 1, A19 = element(19, T) + 1, A20 = element(20, T) + 1, A21 = element(21, T) + 1, A22 = element(22, T) + 1, A23 = element(23, T) +
    1, A24 = element(24, T) + 1, A25 = element(25, T) + 1, A26 = element(26, T) + 1, A27 = element(27, T) + 1, A28 = element(28, T) + 1, A29 =
    element(29, T) + 1, A30 = element(30, T) + 1, A31 = element(31, T) + 1, A32 = element(32, T) + 1, A33 = element(33, T) + 1, A34 = element(34, T) +
    1, A35 = element(35, T) + 1, A36 = element(36, T) + 1, A37 = element(37, T) + 1, A38 = element(38, T) + 1, A39 = element(39, T) + 1, A40 =
    element(40, T) + 1, A41 = element(41, T) + 1, A42 = element(42, T) + 1, A43 = element(43, T) + 1, A44 = element(44, T) + 1, A45 = element(45, T) +
    1, A46 = element(46, T) + 1, A47 = element(47, T) + 1, A48 = element(48, T) + 1, A49 = element(49, T) + 1, A50 = element(50, T) + 1, A51 =
    element(51, T) + 1, A52 = element(52, T) + 1, A53 = element(53, T) + 1, A54 = element(54, T) + 1, A55 = element(55, T) + 1, A56 = element(56, T) +
    1, A57 = element(57, T) + 1, A58 = element(58, T) + 1, A59 = element(59, T) + 1, A60 = element(60, T) + 1, A61 = element(61, T) + 1, A62 =
    element(62, T) + 1, A63 = element(63, T) + 1, A64 = element(64, T) + 1, A65 = element(65, T) + 1, A66 = element(66, T) + 1, A67 = element(67, T) +
    1, A68 = element(68, T) + 1, A69 = element(69, T) + 1, A70 = element(70, T) + 1, A71 = element(71, T) + 1, A72 = element(72, T) + 1, A73 =
    element(73, T) + 1, A74 = element(74, T) + 1, A75 = element(75, T) + 1, A76 = element(76, T) + 1, A77 = element(77, T) + 1, A78 = element(78, T) +
    1, A79 = element(79, T) + 1, A80 = element(80, T) + 1, A81 = element(81, T) + 1, A82 = element(82, T) + 1, A83 = element(83, T) + 1, A84 =
    element(84, T) + 1, A85 = element(85, T) + 1, A86 = element(86, T) + 1, A87 = element(87, T) + 1, A88 = element(88, T) + 1, A89 = element(89, T) +
    1, A90 = element(90, T) + 1, A91 = element(91, T) + 1, A92 = element(92, T) + 1, A93 = element(93, T) + 1, A94 = element(94, T) + 1, A95 =
    element(95, T) + 1, A96 = element(96, T) + 1, A97 = element(97, T) + 1, A98 = element(98, T) + 1, A99 = element(99, T) + 1, A100 = element(100, T)
    + 1, A101 = element(101, T) + 1, A102 = element(102, T) + 1, A103 = element(103, T) + 1, A104 = element(104, T) + 1, A105 = element(105, T) + 1,
    A106 = element(106, T) + 1, A107 = element(107, T) + 1, A108 = element(108, T) + 1, A109 = element(109, T) + 1, A110 = element(110, T) + 1, A111 =
    element(111, T) + 1, A112 = element(112, T) + 1, A113 = element(113, T) + 1, A114 = element(114, T) + 1, A115 = element(115, T) + 1, A116 =
    element(116, T) + 1, A117 = element(117, T) + 1, A118 = element(118, T) + 1, A119 = element(119, T) + 1, A120 = element(120, T) + 1, A121 =
    element(121, T) + 1, A122 = element(122, T) + 1, A123 = element(123, T) + 1, A124 = element(124, T) + 1, A125 = element(125, T) + 1, A126 =
    element(126, T) + 1, A127 = element(127, T) + 1, A128 = element(128, T) + 1, A129 = element(129, T) + 1, A130 = element(130, T) + 1, A131 =
    element(131, T) + 1, A132 = element(132, T) + 1, A133 = element(133, T) + 1, A134 = element(134, T) + 1, A135 = element(135, T) + 1, A136 =
    element(136, T) + 1, A137 = element(137, T) + 1, A138 = element(138, T) + 1, A139 = element(139, T) + 1, A140 = element(140, T) + 1, A141 =
    element(141, T) + 1, A142 = element(142, T) + 1, A143 = element(143, T) + 1, A144 = element(144, T) + 1, A145 = element(145, T) + 1, A146 =
    element(146, T) + 1, A147 = element(147, T) + 1, A148 = element(148, T) + 1, A149 = element(149, T) + 1, A150 = element(150, T) + 1, A151 =
    element(151, T) + 1, A152 = element(152, T) + 1, A153 = element(153, T) + 1, A154 = element(154, T) + 1, A155 = element(155, T) + 1, A156 =
    element(156, T) + 1, A157 = element(157, T) + 1, A158 = element(158, T) + 1, A159 = element(159, T) + 1, A160 = element(160, T) + 1, A161 =
    element(161, T) + 1, A162 = element(162, T) + 1, A163 = element(163, T) + 1, A164 = element(164, T) + 1, A165 = element(165, T) + 1, A166 =
    element(166, T) + 1, A167 = element(167, T) + 1, A168 = element(168, T) + 1, A169 = element(169, T) + 1, A170 = element(170, T) + 1, A171 =
    element(171, T) + 1, A172 = element(172, T) + 1, A173 = element(173, T) + 1, A174 = element(174, T) + 1, A175 = element(175, T) + 1, A176 =
    element(176, T) + 1, A177 = element(177, T) + 1, A178 = element(178, T) + 1, A179 = element(179, T) + 1, A180 = element(180, T) + 1, A181 =
    element(181, T) + 1, A182 = element(182, T) + 1, A183 = element(183, T) + 1, A184 = element(184, T) + 1, A185 = element(185, T) + 1, A186 =
    element(186, T) + 1, A187 = element(187, T) + 1, A188 = element(188, T) + 1, A189 = element(189, T) + 1, A190 = element(190, T) + 1, A191 =
    element(191, T) + 1, A192 = element(192, T) + 1, A193 = element(193, T) + 1, A194 = element(194, T) + 1, A195 = element(195, T) + 1, A196 =
    element(196, T) + 1, A197 = element(197, T) + 1, A198 = element(198, T) + 1, A199 = element(199, T) + 1, A200 = element(200, T) + 1, A201 =
    element(201, T) + 1, A202 = element(202, T) + 1, A203 = element(203, T) + 1, A204 = element(204, T) + 1, A205 = element(205, T) + 1, A206 =
    element(206, T) + 1, A207 = element(207, T) + 1, A208 = element(208, T) + 1, A209 = element(209, T) + 1, A210 = element(210, T) + 1, A211 =
    element(211, T) + 1, A212 = element(212, T) + 1, A213 = element(213, T) + 1, A214 = element(214, T) + 1, A215 = element(215, T) + 1, A216 =
    element(216, T) + 1, A217 = element(217, T) + 1, A218 = element(218, T) + 1, A219 = element(219, T) + 1, A220 = element(220, T) + 1, A221 =
    element(221, T) + 1, A222 = element(222, T) + 1, A223 = element(223, T) + 1, A224 = element(224, T) + 1, A225 = element(225, T) + 1, A226 =
    element(226, T) + 1, A227 = element(227, T) + 1, A228 = element(228, T) + 1, A229 = element(229, T) + 1, A230 = element(230, T) + 1, A231 =
    element(231, T) + 1, A232 = element(232, T) + 1, A233 = element(233, T) + 1, A234 = element(234, T) + 1, A235 = element(235, T) + 1, A236 =
    element(236, T) + 1, A237 = element(237, T) + 1, A238 = element(238, T) + 1, A239 = element(239, T) + 1, A240 = element(240, T) + 1, A241 =
    element(241, T) + 1, A242 = element(242, T) + 1, A243 = element(243, T) + 1, A244 = element(244, T) + 1, A245 = element(245, T) + 1, A246 =
    element(246, T) + 1, A247 = element(247, T) + 1, A248 = element(248, T) + 1, A249 = element(249, T) + 1, A250 = element(250, T) + 1, A251 =
    element(251, T) + 1, A252 = element(252, T) + 1, A253 = element(253, T) + 1, A254 = element(254, T) + 1, A255 = element(255, T) + 1, A256 =
    element(256, T) + 1, A257 = element(257, T) + 1, A258 = element(258, T) + 1, A259 = element(259, T) + 1, A260 = element(260, T) + 1, A261 =
    element(261, T) + 1, A262 = element(262, T) + 1, A263 = element(263, T) + 1, A264 = element(264, T) + 1, A265 = element(265, T) + 1, A266 =
    element(266, T) + 1, A267 = element(267, T) + 1, A268 = element(268, T) + 1, A269 = element(269, T) + 1, A270 = element(270, T) + 1, A271 =
    element(271, T) + 1, A272 = element(272, T) + 1, A273 = element(273, T) + 1, A274 = element(274, T) + 1, A275 = element(275, T) + 1, A276 =
    element(276, T) + 1, A277 = element(277, T) + 1, A278 = element(278, T) + 1, A279 = element(279, T) + 1, A280 = element(280, T) + 1, A281 =
    element(281, T) + 1, A282 = element(282, T) + 1, A283 = element(283, T) + 1, A284 = element(284, T) + 1, A285 = element(285, T) + 1, A286 =
    element(286, T) + 1, A287 = element(287, T) + 1, A288 = element(288, T) + 1, A289 = element(289, T) + 1, A290 = element(290, T) + 1, A291 =
    element(291, T) + 1, A292 = element(292, T) + 1, A293 = element(293, T) + 1, A294 = element(294, T) + 1, A295 = element(295, T) + 1, A296 =
    element(296, T) + 1, A297 = element(297, T) + 1, A298 = element(298, T) + 1, A299 = element(299, T) + 1, A300 = element(300, T) + 1, {A300, A299,
    A298, A297, A296, A295, A294, A293, A292, A291, A290, A289, A288, A287, A286, A285, A284, A283, A282, A281, A280, A279, A278, A277, A276, A275,
    A274, A273, A272, A271, A270, A269, A268, A267, A266, A265, A264, A263, A262, A261, A260, A259, A258, A257, A256, A255, A254, A253, A252, A251,
    A250, A249, A248, A247, A246, A245, A244, A243, A242, A241, A240, A239, A238, A237, A236, A235, A234, A233, A232, A231, A230, A229, A228, A227,
    A226, A225, A224, A223, A222, A221, A220, A219, A218, A217, A216, A215, A214, A213, A212, A211, A210, A209, A208, A207, A206, A205, A204, A203,
    A202, A201, A200, A199, A198, A197, A196, A195, A194, A193, A192, A191, A190, A189, A188, A187, A186, A185, A184, A183, A182, A181, A180, A179,
    A178, A177, A176, A175, A174, A173, A172, A171, A170, A169, A168, A167, A166, A165, A164, A163, A162, A161, A160, A159, A158, A157, A156, A155,
    A154, A153, A152, A151, A150, A149, A148, A147, A146, A145, A144, A143, A142, A141, A140, A139, A138, A137, A136, A135, A134, A133, A132, A131,
    A130, A129, A128, A127, A126, A125, A124, A123, A122, A121, A120, A119, A118, A117, A116, A115, A114, A113, A112, A111, A110, A109, A108, A107,
    A106, A105, A104, A103, A102, A101, A100, A99, A98, A97, A96, A95, A94, A93, A92, A91, A90, A89, A88, A87, A86, A85, A84, A83, A82, A81, A80, A79,
    A78, A77, A76, A75, A74, A73, A72, A71, A70, A69, A68, A67, A66, A65, A64, A63, A62, A61, A60, A59, A58, A57, A56, A55, A54, A53, A52, A51, A50,
    A49, A48, A47, A46, A45, A44, A43, A42, A41, A40, A39, A38, A37, A36, A35, A34, A33, A32, A31, A30, A29, A28, A27, A26, A25, A24, A23, A22, A21,
    A20, A19, A18, A17, A16, A15, A14, A13, A12, A11, A10, A9, A8, A7, A6, A5, A4, A3, A2, A1}.
