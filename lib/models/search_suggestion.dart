/// 搜索建议的强类型模型（之前在 service/UI 间传裸 Map，每次构建再做类型猜测约）。
class SearchSuggestion {
  final String name;
  final String? artist;

  const SearchSuggestion({required this.name, this.artist});

  factory SearchSuggestion.fromJson(Map<String, dynamic> json) {
    final rawName = json['name'];
    String? artist;
    final rawArtist = json['artist'];
    if (rawArtist is Map) {
      // artist: {name: '...'}
      if (rawArtist['name'] != null) artist = '${rawArtist['name']}';
    } else if (rawArtist != null) {
      artist = '$rawArtist';
    } else if (json['author'] != null) {
      artist = '${json['author']}';
    }
    return SearchSuggestion(
      name: rawName == null ? '' : '$rawName',
      artist: (artist == null || artist.isEmpty) ? null : artist,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SearchSuggestion &&
          runtimeType == other.runtimeType &&
          name == other.name &&
          artist == other.artist;

  @override
  int get hashCode => Object.hash(name, artist);
}
