% SYNTAX TEST "source.kylix"
-module(exemplo).
ola(P) get "/" ->
%      ^^^ keyword.other.route.kylix
    Nome = P?.nome ?? "visitante",
%           ^^ keyword.operator.kylix
%                  ^^ keyword.operator.kylix
    ~f"Olá {{Nome}}".
%          ^^^^^^^^ variable.other.interpolation.kylix
filtra(L) -> [from X in L where X !== 0 select X].
%             ^^^^ keyword.control.kylix
%                                 ^^^ keyword.operator.kylix
ordena(L) -> [from X in L order by X desc select X].
%                         ^^^^^ keyword.control.kylix
%                               ^^ keyword.control.kylix
%                                   ^^^^ keyword.control.kylix
opcional(P) -> P?.nome ?? "sem nome".
%               ^^ keyword.operator.kylix
%                      ^^ keyword.operator.kylix
% defer ??
% ^^^^^ comment.line.percentage.erlang
